#pragma once
// MotoPeek 音乐页：视频同款黑胶播放器（定版 v1.4.9）
// 黑胶唱片铺满圆屏 + 中心实时专辑封面（顺时针慢转）+ 左右切歌键 + 点封面暂停
// 无唱臂；音量由实体键控制，右侧短白色半弧仅调节时弹出
#include "Config.h"
#include "Gfx.h"
#include <esp_heap_caps.h>

#define COVER_W 200
#define COVER_H 200
// 双缓冲：coverBuf 只读（渲染采样），coverBackBuf 后台接收。整张收齐后交换指针，
// 避免边收边写导致「一帧一帧覆盖上一张封面」的卡顿观感。
static uint16_t *coverBuf = nullptr;
static uint16_t *coverBackBuf = nullptr;
static size_t coverBackFill = 0;      // 后台已连续写入的像素数（按包顺序）
static bool coverReady = false;
static float coverAngle = 0;
static uint32_t coverTickAt = 0;
static uint32_t coverPlayMs = 0;   // 累计播放毫秒：角度由它直接换算，帧率波动也不抖
#define COVER_DEG_PER_SEC 20.0f   // 18 秒一圈（与定版预览一致，顺时针慢转）

void coverInit() {
  coverBuf = (uint16_t *)heap_caps_malloc(COVER_W * COVER_H * 2, MALLOC_CAP_SPIRAM);
  coverBackBuf = (uint16_t *)heap_caps_malloc(COVER_W * COVER_H * 2, MALLOC_CAP_SPIRAM);
  if (!coverBuf || !coverBackBuf) { Serial.println("MotoPeek: cover buffer failed"); return; }
  // 默认海报：无推送时用暗紫渐变，保证界面不空
  for (int y = 0; y < COVER_H; y++)
    for (int x = 0; x < COVER_W; x++) {
      float u = x / (float)COVER_W, v = y / (float)COVER_H;
      uint32_t r = (uint32_t)(30 + 90 * u), g = (uint32_t)(16 + 40 * v), b = (uint32_t)(55 + 100 * (1 - u));
      uint16_t c = (uint16_t)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
      coverBuf[y * COVER_W + x] = c;
      coverBackBuf[y * COVER_W + x] = c;
    }
}

// 二进制封面包：'V' + uint16 起始像素 + uint16 像素数 + RGB565 数据
// 全部写进后台缓冲；收齐整张后一次交换指针，渲染下一帧直接看到完整新封面。
void feedCover(const uint8_t *d, size_t len) {
  if (!coverBuf || !coverBackBuf || len < 5) return;
  uint16_t off = (uint16_t)(d[1] | (d[2] << 8));
  uint16_t cnt = (uint16_t)(d[3] | (d[4] << 8));
  if ((size_t)off + cnt > COVER_W * COVER_H || len < 5 + (size_t)cnt * 2) return;
  // 收到的包必须按顺序拼接；乱序/丢包时整张作废，等 App 重发，绝不把半成品切到前台
  if (off != coverBackFill) {
    if (off == 0) coverBackFill = 0;   // 新一张开始
    else return;
  }
  memcpy(coverBackBuf + off, d + 5, (size_t)cnt * 2);
  coverBackFill += cnt;
  if (coverBackFill >= COVER_W * COVER_H) {
    uint16_t *tmp = coverBuf;          // 原子交换：渲染只读 coverBuf，永远看到完整图
    coverBuf = coverBackBuf;
    coverBackBuf = tmp;
    coverBackFill = 0;
    coverReady = true;
    music.dirty = true;
  }
  // 未收齐时不置 dirty：旧封面继续使用，用户不会看到逐帧覆盖的过程
}

// 中文助手 cjkText / cjkWidth 在 Gfx.h，音乐页与胎压页共用

// 居中的黑胶唱片：盘面纹路 + 中心旋转封面标签。铺满圆屏，无唱臂。
#define DISC_CY CX          // 唱片圆心：屏幕正中
#define DISC_R  232         // 唱片半径：铺满整个圆屏（100%，圆屏半径 233）
#define LABEL_R 132         // 中心封面标签半径：约占唱片 57%

// ===== 高质感黑胶（定版 v1.4.12）=====
// 深黑盘面 + 细密同心沟槽 + 曲目分隔环 + run-out + 外缘亮环；
// 一道柔和镜面反光缓慢扫过盘面并淡入淡出；中心封面实时跟随且顺时针慢转。
// 所有几何量（半径/角度/沟槽/反光形状）在首次绘制时预计算成 LUT 存 PSRAM，
// 每帧只做查表 + 整数乘加，避免逐像素 sqrt/atan2/exp 造成旋转卡顿。
#define VINYL_RMAX 232
static uint8_t *vinylRadMap = nullptr;    // 每像素半径 0..232，盘外=255（PSRAM）
static uint8_t *vinylAngMap = nullptr;    // 每像素极角 0..359（PSRAM）
static uint8_t  vinylBase[VINYL_RMAX + 1];    // 半径 -> 盘面 8bit 灰度（沟槽/分隔环/run-out/外缘）
static uint8_t  vinylRadGain[VINYL_RMAX + 1]; // 半径 -> 反光增益（含径向包络 + 沟槽细纹调制）
static uint8_t  vinylSheenAng[360];       // 相对角 -> 反光形状 0..255（主瓣 + 对侧次瓣）
static uint16_t vinylGray[256];           // 8bit 灰度 -> 中性灰 RGB565（G 按 6 位映射，绝不偏色）
static bool vinylBuilt = false;

static float vsStep(float a, float b, float x) {
  float t = constrain((x - a) / (b - a), 0.0f, 1.0f);
  return t * t * (3 - 2 * t);
}
static float vsLobe(float deg, float c, float w) {
  float d = deg - c;
  while (d > 180.0f) d -= 360.0f;
  while (d < -180.0f) d += 360.0f;
  return expf(-0.5f * (d / w) * (d / w));
}

static void vinylBuild() {
  // 中性灰 LUT：先降到 5bit，再用已验证的 gray565 公式 g=v5*63/31 配 6bit G。
  // 若 G 直接用 v8*63/255 会与 R/B 量化不一致而偏绿（历史踩过发紫/发蓝的坑）。
  for (int v = 0; v < 256; v++) {
    int v5 = v >> 3;
    int g = (v5 * 63 + 15) / 31;
    if (g > 63) g = 63;
    vinylGray[v] = (uint16_t)((v5 << 11) | (g << 5) | v5);
  }
  // 盘面静态层 + 反光径向增益
  for (int d = 0; d <= VINYL_RMAX; d++) {
    float base = 2.0f + 5.0f * powf((float)d / (float)VINYL_RMAX, 2.2f);
    float gf = 0.5f + 0.5f * cosf((float)d * 2.0f * PI / 1.7f);
    float track = 0.0f;
    for (int rr = LABEL_R + 30; rr < VINYL_RMAX - 5; rr += 34)
      track += 2.5f * expf(-0.5f * powf((float)(d - rr) / 1.3f, 2));
    float vis = vsStep(LABEL_R + 4, LABEL_R + 16, d) * vsStep(VINYL_RMAX - 2, VINYL_RMAX - 24, d);
    float runout = 6.0f * expf(-0.5f * powf((float)(d - (LABEL_R + 9)) / 7.0f, 2));
    float rim = 26.0f * expf(-0.5f * powf((float)(d - (VINYL_RMAX - 2.5f)) / 2.2f, 2));
    float b = base + (gf * 1.2f + track) * vis + runout + rim;
    vinylBase[d] = (uint8_t)constrain((int)b, 0, 255);
    float rp = vsStep(LABEL_R + 2, LABEL_R + 26, d) * vsStep(VINYL_RMAX - 1, VINYL_RMAX - 38, d);
    float gain = rp * (1.0f + 0.3f * gf) * 32.0f;   // 定点 ×32：径向包络 + 沟槽细纹调制
    vinylRadGain[d] = (uint8_t)constrain((int)gain, 0, 255);
  }
  // 反光形状：左上主瓣（核心 + 光晕）+ 右下对侧次瓣（直接存 8bit 幅度，峰值≈122）
  for (int i = 0; i < 360; i++) {
    float deg = (float)i;
    float sh = vsLobe(deg, -52.0f, 9.0f) * 92.0f + vsLobe(deg, -52.0f, 26.0f) * 30.0f
             + vsLobe(deg, 128.0f, 8.0f) * 38.0f + vsLobe(deg, 128.0f, 22.0f) * 14.0f;
    vinylSheenAng[i] = (uint8_t)constrain((int)sh, 0, 255);
  }
  // 每像素半径 / 极角表（一次性）
  size_t n = (size_t)LCD_WIDTH * LCD_HEIGHT;
  vinylRadMap = (uint8_t *)heap_caps_malloc(n, MALLOC_CAP_SPIRAM);
  vinylAngMap = (uint8_t *)heap_caps_malloc(n, MALLOC_CAP_SPIRAM);
  if (!vinylRadMap || !vinylAngMap) {
    Serial.println("MotoPeek: vinyl LUT alloc failed");
    if (vinylRadMap) { heap_caps_free(vinylRadMap); vinylRadMap = nullptr; }
    if (vinylAngMap) { heap_caps_free(vinylAngMap); vinylAngMap = nullptr; }
    return;
  }
  for (int y = 0; y < LCD_HEIGHT; y++) {
    int dy = y - CX;
    for (int x = 0; x < LCD_WIDTH; x++) {
      int dx = x - CX;
      int d2 = dx * dx + dy * dy;
      size_t p = (size_t)y * LCD_WIDTH + x;
      if (d2 > VINYL_RMAX * VINYL_RMAX) { vinylRadMap[p] = 255; continue; }
      int d = (int)sqrtf((float)d2);
      if (d > VINYL_RMAX) d = VINYL_RMAX;
      vinylRadMap[p] = (uint8_t)d;
      float a = atan2f((float)dy, (float)dx);
      int ang = (int)((a + PI) * 180.0f / PI);
      if (ang >= 360) ang -= 360;
      if (ang < 0) ang += 360;
      vinylAngMap[p] = (uint8_t)ang;
    }
  }
  vinylBuilt = true;
}

static void drawVinylDisc() {
  if (!vinylBuilt) vinylBuild();
  // 反光动画：由累计播放时间驱动，暂停时静止（与封面一致）
  int sweep = (int)(coverPlayMs * 360UL / 26000UL) % 360;              // 26 秒扫一圈
  float fadeF = 0.18f + 0.77f * (0.5f + 0.5f * sinf(2.0f * PI * (float)coverPlayMs / 9000.0f));  // 9 秒淡入淡出
  int fade = (int)(fadeF * 255.0f);

  if (vinylBuilt) {
    // 盘面 + 反光环带（封面区 d<=LABEL_R+2 跳过，留给下面的封面）
    for (int y = CX - DISC_R; y <= CX + DISC_R; y++) {
      int row = y * LCD_WIDTH;
      for (int x = CX - DISC_R; x <= CX + DISC_R; x++) {
        size_t p = row + x;
        int d = vinylRadMap[p];
        if (d > VINYL_RMAX || d <= LABEL_R + 2) continue;
        int v = vinylBase[d];
        int rel = (int)vinylAngMap[p] - sweep;
        if (rel < 0) rel += 360;
        int sh = (vinylSheenAng[rel] * vinylRadGain[d]) >> 5;   // 幅度×增益(/32)
        sh = (sh * fade) >> 8;
        v += sh;
        if (v > 255) v = 255;
        fb[p] = vinylGray[v];
      }
    }
  } else {
    // 内存不足时的降级：纯黑盘面 + 暗纹，保证界面不空
    for (int y = DISC_CY - DISC_R; y <= DISC_CY + DISC_R; y++) {
      int dy = y - DISC_CY;
      for (int x = CX - DISC_R; x <= CX + DISC_R; x++) {
        int dx = x - CX, d2 = dx * dx + dy * dy;
        if (d2 > DISC_R * DISC_R) continue;
        fbPixel(x, y, C_BLACK);
      }
    }
  }

  // 中心封面标签：反向旋转采样实时专辑封面（顺时针）
  float a = -coverAngle * PI / 180.0f;
  float ca = cosf(a), sa = sinf(a);
  const float scale = (float)COVER_W / (2 * LABEL_R);
  for (int dy = -LABEL_R; dy <= LABEL_R; dy++) {
    int sy = DISC_CY + dy;
    for (int dx = -LABEL_R; dx <= LABEL_R; dx++) {
      if (dx * dx + dy * dy > LABEL_R * LABEL_R) continue;
      float fx = COVER_W / 2.0f + (dx * ca - dy * sa) * scale;
      float fy = COVER_H / 2.0f + (dx * sa + dy * ca) * scale;
      int ix = (int)fx, iy = (int)fy;
      uint16_t c = C_BLACK;
      if ((unsigned)ix < COVER_W && (unsigned)iy < COVER_H) c = coverBuf[iy * COVER_W + ix];
      fbPixel(CX + dx, sy, c);
    }
  }
  // 定版：封面外无描边、中心无轴孔、无唱臂，中间就是一张干净的专辑封面
}

void drawCoverFull() {
  fbClear(C_BLACK);
  drawVinylDisc();
}

// 按可用宽度自适应字号的长文本绘制：先缩小字号，必要时截断加省略号
static void drawFitText(const char *s, int cx, int yTop, int maxSize, int maxWidth, uint16_t color) {
  if (!s || !s[0]) return;
  for (int size = maxSize; size >= 1; size--) {
    if (cjkWidth(s, size) <= maxWidth) { cjkText(s, cx, yTop, size, color); return; }
  }
  int cut = (int)strlen(s);
  while (cut > 1 && cjkWidth(s, 1) > maxWidth - 12) {
    cut--;
    while (cut > 0 && ((unsigned char)s[cut] & 0xC0) == 0x80) cut--;
  }
  char buf[80];
  int n = min(cut, (int)sizeof(buf) - 4);
  memcpy(buf, s, n);
  buf[n] = '.'; buf[n + 1] = '.'; buf[n + 2] = '.'; buf[n + 3] = 0;
  cjkText(buf, cx, yTop, 1, color);
}

// 角度推进：只在真正播放且当前可见页时由主循环每帧调用。
// 用累计播放毫秒换算绝对角度，帧率波动也不抖；每圈归零避免 float 精度下降。
void coverAdvance(bool visibleAndPlaying) {
  uint32_t now = millis();
  if (visibleAndPlaying) {
    if (!coverTickAt) coverTickAt = now;
    uint32_t dt = now - coverTickAt;
    coverTickAt = now;
    if (dt > 0 && dt < 1000) coverPlayMs += dt;
  } else {
    coverTickAt = 0;
  }
  const uint32_t oneTurnMs = (uint32_t)(360000.0f / COVER_DEG_PER_SEC);
  if (coverPlayMs >= oneTurnMs) coverPlayMs %= oneTurnMs;
  coverAngle = coverPlayMs * COVER_DEG_PER_SEC / 1000.0f;
}

// 右侧贴合屏幕边缘的白色半弧音量指示：仅 volShowUntil 到期前绘制，到点自动消失。
// 音量 0 在下(+A0°)、100 在上(-A0°)，越大越往上；白色凹槽 + 白色填充 + 白色游标；无数字。
static void drawVolumeArc() {
  uint32_t until = music.volShowUntil;
  if (!until || millis() >= until) return;
  uint32_t remain = until - millis();
  uint8_t k = remain > 500 ? 32 : (uint8_t)(32 * remain / 500);  // 0~32，最后 500ms 淡出
  if (k == 0) return;

  const float R = 208.0f;      // 弧半径：贴近右边缘（CX=233）
  const float A0 = 25.0f;      // 半弧跨度：-25°~+25°（定版：弧更短）
  const int arcW = 9;
  int vol = constrain(music.volume, 0, 100);
  int fillEnd = A0 - (int)(2 * A0 * vol / 100.0f);

  // 1) 凹槽底弧：暗灰立体槽
  for (int a = -A0; a <= A0; a++) {
    float r = a * PI / 180.0f;
    float ca = cosf(r), sa = sinf(r);
    for (int w = 0; w < arcW; w++) {
      int rr = (int)R - w;
      uint16_t base = (w <= 1 || w >= arcW - 2) ? 0x0841 : 0x2945;   // RGB565 中性灰（原 0x080808/0x2A2A2A 是 24 位，截断后偏蓝紫）
      fbPixel(CX + (int)lroundf(ca * rr), CX + (int)lroundf(sa * rr), blend565(base, C_BLACK, k));
    }
  }
  // 2) 填充弧：白色，音量越高越亮
  for (int a = fillEnd; a <= A0; a++) {
    float r = a * PI / 180.0f;
    float ca = cosf(r), sa = sinf(r);
    uint16_t base = blend565(0xBDF7, C_WHITE, (uint32_t)(32 * (A0 - a) / (2 * A0)));   // 0xBDF7 = 中性灰189
    for (int w = 0; w < arcW; w++) {
      int rr = (int)R - w;
      uint16_t c = (w <= 1 || w >= arcW - 2) ? dim565(base, 24) : base;
      fbPixel(CX + (int)lroundf(ca * rr), CX + (int)lroundf(sa * rr), blend565(c, C_BLACK, k));
    }
  }
  // 3) 起始端圆角收口
  {
    float rs = A0 * PI / 180.0f;
    aaDisc(CX + (int)lroundf(cosf(rs) * (R - arcW / 2)),
           CX + (int)lroundf(sinf(rs) * (R - arcW / 2)), arcW / 2,
           blend565(0xBDF7, C_BLACK, k));
  }
  // 4) 白色游标：外圈淡灰 + 内芯纯白
  {
    float r = fillEnd * PI / 180.0f;
    int gx = CX + (int)lroundf(cosf(r) * (R - arcW / 2));
    int gy = CX + (int)lroundf(sinf(r) * (R - arcW / 2));
    aaDisc(gx, gy, 9, blend565(0x8C51, C_BLACK, k));   // 0x8C51 = 中性灰138
    aaDisc(gx, gy, 5, blend565(C_WHITE, C_BLACK, k));
  }
}

// 左右切歌键：半透明磨砂圆钮 + 白色 |◀ / ▶| 图标，按下时高亮。
// 圆心与 Pages.h musicButtonAt 的命中区严格一致：左 CX-181 / 右 CX+181，y=CX，半径 32。
static void drawMusicKeys() {
  const int cy = CX;
  for (int i = 0; i < 2; i++) {
    int cx = (i == 0) ? CX - 181 : CX + 181;
    bool pressed = (music.pressed == (i == 0 ? 0 : 2));
    aaDisc(cx, cy, 33, 0x6B6D);                        // 外圈描边（RGB565 中性灰110）
    aaDisc(cx, cy, 31, pressed ? 0x6B4D : 0x31A6);     // 磨砂内芯（灰106/灰52，按下更亮）
    uint16_t c = C_WHITE;
    int sign = (i == 0) ? -1 : 1;                       // 左=上一首 |◀；右=下一首 ▶|
    // 与定版 UI 图严格一致：竖线始终在外侧，三角尖端朝外
    // 左键 |◀：竖线在左(cx-13)，三角尖朝左(cx-7)；右键 ▶|：三角尖朝右(cx+7)，竖线在右(cx+9)
    if (sign < 0) {
      gfx->fillTriangle(cx + 6, cy - 11, cx + 6, cy + 11, cx - 7, cy, c);
      gfx->fillRect(cx - 13, cy - 11, 4, 22, c);
    } else {
      gfx->fillTriangle(cx - 6, cy - 11, cx - 6, cy + 11, cx + 7, cy, c);
      gfx->fillRect(cx + 9, cy - 11, 4, 22, c);
    }
  }
}

void drawMusicPageNew() {
  // 角度由主循环的 coverAdvance() 统一推进；本函数只按当前角度绘制。
  drawCoverFull();

  // 信息层：唱片铺满后，文字放在封面下方(y≈358)的黑色盘面上，避免压住封面。
  // 行距按 cubic11 字体实测占位排布（cjkText 的 cursor=yTop+12*size，
  // 中文 char_height≈11/char_y≈-3 => 字形顶=cursor-8*size、底=cursor+3*size）：
  //   歌名 s2 yTop=366 -> 字形 374..396
  //   歌手 s1 yTop=400 -> 字形 404..415   (与歌名间距 8px)
  //   时间   y=422    -> 字形 422..428   (内置5x7, 与歌手间距 7px)
  //   分页点 y=444 r4 -> 440..448        (与时间间距 12px)
  // 各行间距均 >=7px，杜绝歌名/歌手/时间与页码相互重叠。
  char t[64], ar[64], buf[48];
  snprintf(t, sizeof(t), "%s", music.title[0] ? music.title : "No Track");
  snprintf(ar, sizeof(ar), "%s", music.artist[0] ? music.artist : "--");
  drawFitText(t, CX, 366, 2, 230, C_WHITE);
  drawFitText(ar, CX, 400, 1, 230, 0xCE37);   // 浅暖灰（原 0xC8C4BC 截断后偏紫）

  snprintf(buf, sizeof(buf), "%d:%02d / %d:%02d",
           music.elapsed / 60, music.elapsed % 60, music.total / 60, music.total % 60);
  printCentered(buf, CX, 422, 1, 0xAD33);   // 中灰（原 0xA8A49C 截断后偏紫）

  drawMusicKeys();   // 左右切歌键（点封面暂停由 touchPoll 处理）
  drawVolumeArc();   // 音量变化时弹出的白色半弧（无操作自动消失）
  drawPageDots();
}
