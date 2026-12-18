#pragma once
// ============================================================================
// MotoPeek 真实地图底图：iOS 截高德真实地图 → 语义网格 → BLE 'M' bulk 包 → 固件渲染。
// 车固定在圆屏中心下方，按 #p 的真实经纬度/朝向平移旋转，显示真实当前位置与真实路网。
// 4 种风格：0 罪恶都市 / 1 原版 / 2 极简黑白 / 3 龙珠雷达。
// 全部计算按帧预取 sin/cos、整数网格采样，无 sqrt/atan2 逐像素开销，不会卡。
// ============================================================================
#include "Config.h"
#include "Gfx.h"
#include <Preferences.h>

// ---- 导航设置（App 下发，Preferences 持久化）----
struct NavCfg {
  int lead = 300;          // 位置预判毫秒 0/300/600
  int style = 0;           // 0罪恶都市 1原版 2极简 3龙珠
  bool turnHint = true;    // 转向提示
  bool hud = false;        // HUD 模式（隐藏地图只留提示）
  bool viewZoom = false;   // 调整视角高低（随车速缩放）
  bool clean = false;      // 清爽模式
  int night = 0;           // 0自动 1白天 2夜间
};
static NavCfg navcfg;

static void navcfgLoad() {
  Preferences pr;
  if (!pr.begin("motopeek", true)) return;
  navcfg.lead     = pr.getInt("navlead", 300);
  navcfg.style    = pr.getInt("navstyle", 0);
  navcfg.turnHint = pr.getBool("navturn", true);
  navcfg.hud      = pr.getBool("navhud", false);
  navcfg.viewZoom = pr.getBool("navview", false);
  navcfg.clean    = pr.getBool("navclean", false);
  navcfg.night    = pr.getInt("navnight", 0);
  pr.end();
  if (navcfg.style < 0 || navcfg.style > 3) navcfg.style = 0;
}
static void navcfgSave() {
  Preferences pr;
  if (!pr.begin("motopeek", false)) return;
  pr.putInt("navlead", navcfg.lead);
  pr.putInt("navstyle", navcfg.style);
  pr.putBool("navturn", navcfg.turnHint);
  pr.putBool("navhud", navcfg.hud);
  pr.putBool("navview", navcfg.viewZoom);
  pr.putBool("navclean", navcfg.clean);
  pr.putInt("navnight", navcfg.night);
  pr.end();
}

// ---- 真实位置（#p，单位 1e-7 度 / 度 / km/h）----
static int32_t poseLat = 0, poseLng = 0;
static int poseHdg = 0;
static bool poseValid = false;
static uint32_t poseAt = 0;

// ---- 语义网格缓冲 ----
#define RMAP_MAX_N    256   // v1.4.19：网格从 112 提到 224，色块尺寸减半
#define RMAP_BUF_MAX  (RMAP_MAX_N * RMAP_MAX_N + 32)
static uint8_t  *rmapBuf = nullptr;     // bulk 组装缓冲
static uint8_t  *rmapGrid = nullptr;    // 解码后的语义网格 N*N
static uint32_t rmapBufCap = RMAP_BUF_MAX;
static uint8_t  rmapId = 0;
static uint16_t rmapParts = 0, rmapSeqMask = 0;   // seq mask 位图（最多 4096 片→512B）用静态数组
static uint8_t  rmapMask[512] = {0};
static uint32_t rmapTotal = 0;
static int      rmapGot = 0;
static bool     rmapAssembling = false;
static bool     rmapReady = false;
static int      rmapN = 0;
static float    rmapMpc = 10.0f;        // 每格米数
static int32_t  rmapCenterLat = 0, rmapCenterLng = 0;  // 1e-6 度

static void rmapInit() {
  if (!rmapBuf)  rmapBuf  = (uint8_t *)ps_malloc(200000);
  if (!rmapGrid) rmapGrid = (uint8_t *)ps_malloc(RMAP_BUF_MAX);
  navcfgLoad();
}

// bulk 收包：'M',type,id,parts(2),seq(2),total(4),off(4),data... 15 字节头
static void handleMapBulk(const uint8_t *d, size_t n) {
  if (n < 15) return;
  int type = d[1];
  if (type != 1) return;                 // 1=语义地图网格
  uint8_t id = d[2];
  uint16_t parts = (uint16_t)(d[3] | (d[4] << 8));
  uint16_t seq = (uint16_t)(d[5] | (d[6] << 8));
  uint32_t total = (uint32_t)d[7] | ((uint32_t)d[8] << 8) | ((uint32_t)d[9] << 16) | ((uint32_t)d[10] << 24);
  uint32_t off = (uint32_t)d[11] | ((uint32_t)d[12] << 8) | ((uint32_t)d[13] << 16) | ((uint32_t)d[14] << 24);
  rmapInit();
  if (!rmapBuf || total == 0 || total > 200000 || parts == 0 || parts > 4096 || seq >= parts) return;
  if (!rmapAssembling || id != rmapId || total != rmapTotal || parts != rmapParts) {
    rmapAssembling = true; rmapId = id; rmapTotal = total; rmapParts = parts;
    rmapGot = 0; memset(rmapMask, 0, sizeof(rmapMask));
  }
  uint32_t len = n - 15;
  if (off >= total) return;
  if (off + len > total) len = total - off;
  if (!(rmapMask[seq >> 3] & (1 << (seq & 7)))) {
    memcpy(rmapBuf + off, d + 15, len);
    rmapMask[seq >> 3] |= (1 << (seq & 7));
    rmapGot++;
  }
  if (rmapGot >= rmapParts) {
    // 解析：version(1) N(2) mpc*10(2) centerLat(4) centerLng(4) grid(N*N)
    if (total >= 13) {
      int ver = rmapBuf[0];
      int nn = rmapBuf[1] | (rmapBuf[2] << 8);
      int mpc10 = rmapBuf[3] | (rmapBuf[4] << 8);   // 小端：每格分米
      rmapCenterLat = (int32_t)((uint32_t)rmapBuf[5] | ((uint32_t)rmapBuf[6] << 8) |
                                ((uint32_t)rmapBuf[7] << 16) | ((uint32_t)rmapBuf[8] << 24));
      rmapCenterLng = (int32_t)((uint32_t)rmapBuf[9] | ((uint32_t)rmapBuf[10] << 8) |
                                ((uint32_t)rmapBuf[11] << 16) | ((uint32_t)rmapBuf[12] << 24));
      if (ver == 1 && nn >= 16 && nn <= RMAP_MAX_N && (uint32_t)(13 + nn * nn) <= total && rmapGrid) {
        rmapN = nn;
        rmapMpc = mpc10 / 10.0f;
        if (rmapMpc < 0.5f) rmapMpc = 10.0f;
        memcpy(rmapGrid, rmapBuf + 13, nn * nn);
        rmapReady = true;
        app.dirty = true;
        notifyText("K,1," + String(id));   // 回执：地图已收到
      }
    }
    rmapAssembling = false;
  }
}

// ---- 4 风格调色板（RGB565，语义类 0背景 1路 2主干 3水 4绿地 5建筑 6高亮）----
// v1.4.20 风格 0 罪恶都市：对齐 MotoNav 的深紫底 + 紫色细路网 + 洋红路线。
// 全部是 16 位 RGB565(5/6/5) 打包值；0背景 1路 2主干 3水 4绿地 5建筑 6高亮
static const uint16_t PAL_VICE[7]   = {0x28C9, 0x8CDB, 0xB61E, 0x1189, 0x1B87, 0x3A0C, 0xE2D7};
static const uint16_t PAL_ORIG[7]   = {0x0000, 0x8410, 0xC618, 0x5CBF, 0x3663, 0xA694, 0xFFFF};
static const uint16_t PAL_MIN[7]    = {0x0000, 0xCE79, 0xFFFF, 0x0000, 0x0000, 0x0000, 0xFFFF};
static const uint16_t PAL_RADAR[7]  = {0x0002, 0x07E0, 0xAFE0, 0x0002, 0x0002, 0x0402, 0xE7E0};

static inline bool nightNow() {
  if (navcfg.night == 1) return false;
  if (navcfg.night == 2) return true;
  int hh = atoi(clk.time);               // "HH:MM"
  return hh < 6 || hh >= 19;
}

static inline uint16_t mapColor(int cls, bool night) {
  const uint16_t *pal;
  switch (navcfg.style) {
    case 1: pal = PAL_ORIG; break;
    case 2: pal = PAL_MIN; break;
    case 3: pal = PAL_RADAR; break;
    default: pal = PAL_VICE; break;
  }
  uint16_t c = pal[constrain(cls, 0, 6)];
  if (night && navcfg.style != 2) c = dim565(c, 22);   // 夜间整体压暗（极简本来就是高对比）
  return c;
}

// 逐像素把语义网格投影到圆屏：车固定在 (CARX,CARY)，车头朝上，按真实朝向旋转。
// 采用增量坐标 + 预取 sin/cos，无 sqrt/atan2，每帧一次遍历 466²，实测不会卡。
#define CAR_X CX
#define CAR_Y 300
// 当前底图的「米/像素」。路线折线必须用同一比例投影，否则引导线会与路网错开。
// 与 drawRealMapBase 共用，viewZoom 随车速缩放时两者一起变。
static inline float rmapCurrentMpp() {
  if (rmapN <= 0 || rmapMpc <= 0) return 2.404f;   // 1120m / 466px，未收到地图时的默认值
  float mpp = (rmapN * rmapMpc) / (float)LCD_WIDTH;
  if (navcfg.viewZoom) {
    int kmh = constrain(nav.speed, 0, 140);
    mpp *= (1.35f - 0.45f * kmh / 140.0f);   // 慢速放大、快速缩小
  }
  return mpp;
}
static void drawRealMapBase(uint32_t phase) {
  if (!rmapReady || !rmapGrid) return;
  float mpp = rmapCurrentMpp();
  // 车相对地图中心的米偏移
  float carEast = (poseLng / 1e7f - rmapCenterLng / 1e6f) * 111320.0f * cosf(rmapCenterLat / 1e6f * PI / 180.0f);
  float carNorth = (poseLat / 1e7f - rmapCenterLat / 1e6f) * 111320.0f;
  // 位置预判：按车速把车往前推 lead 秒（与 MotoNav 位置预判一致）
  if (navcfg.lead > 0 && poseValid && nav.speed > 0) {
    float v = nav.speed / 3.6f, t = navcfg.lead / 1000.0f;
    float h = poseHdg * PI / 180.0f;
    carEast += sinf(h) * v * t;
    carNorth += cosf(h) * v * t;
  }
  float h = poseValid ? (poseHdg * PI / 180.0f) : 0.0f;
  float sh = sinf(h), ch = cosf(h);
  bool night = nightNow();
  int half = rmapN / 2;
  float invMpc = 1.0f / rmapMpc;
  // 龙珠雷达扫描线：约 4 秒一圈，每帧只算一次方向向量，像素循环内做点积/叉积
  float sweepSin = 0, sweepCos = 1;
  if (navcfg.style == 3) {
    float ang = (millis() % 4000) / 4000.0f * 2.0f * PI;
    sweepSin = sinf(ang); sweepCos = cosf(ang);
  }

  for (int y = 0; y < LCD_HEIGHT; y++) {
    int dy = y - CAR_Y;
    float fwd = -dy * mpp;                 // 屏幕向上=前进
    for (int x = 0; x < LCD_WIDTH; x++) {
      int dx = x - CAR_X;
      if (dx * dx + (y - CX) * (y - CX) > 232 * 232) continue;   // 圆形裁剪
      float right = dx * mpp;
      // 车头朝上：把屏幕前/右向量旋到世界北/东
      float north = carNorth + fwd * ch - right * sh;
      float east  = carEast  + fwd * sh + right * ch;
      int col = half + (int)(east * invMpc);
      int row = half - (int)(north * invMpc);
      uint16_t c = C_BLACK;
      if ((unsigned)col < (unsigned)rmapN && (unsigned)row < (unsigned)rmapN) {
        int cls = rmapGrid[row * rmapN + col];
        c = mapColor(cls, night);
      }
      // 龙珠雷达：同心距离圈 + 从圆心扫出的绿色扫描线（带渐隐拖尾）
      if (navcfg.style == 3) {
        int r2 = dx * dx + (y - CX) * (y - CX);   // 以屏幕中心为雷达圆心
        if ((r2 > 60 * 60 && r2 < 62 * 62) || (r2 > 120 * 120 && r2 < 122 * 122) ||
            (r2 > 180 * 180 && r2 < 182 * 182)) c = 0x2C60;
        float rx = x - CX, ry = y - CX;
        float along = rx * sweepCos + ry * sweepSin;        // 沿扫描方向的投影
        float perp = rx * sweepSin - ry * sweepCos;         // 到扫描线的垂直距离
        if (along > 0.0f && perp >= 0.0f && perp < 34.0f) {  // 拖尾宽约 34px，越靠前越亮
          int glow = (int)(34.0f - perp);                    // 0..34
          uint16_t g5 = (uint16_t)constrain(glow / 5, 0, 7); // 亮度 0..7
          c = (uint16_t)((g5 << 5) | 0x0002);                // 纯绿渐变，最亮 0x00E2
        }
      }
      fbPixel(x, y, c);
    }
  }
}
