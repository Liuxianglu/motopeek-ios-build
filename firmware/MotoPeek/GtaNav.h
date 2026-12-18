#pragma once
// MotoPeek 导航页：超级马里奥风格重渲染的真实城市地图。
// 保留真实城市布局（有机路网 / 沿街建筑 / 右侧大片水域 / 绿地公园 / 主干道路线 / 白色箭头），
// 但整体用超级马里奥的鲜艳卡通像素风绘制：草原、砖块楼、金币轨迹、问号方块、水管。
// 纯 framebuffer 绘制，静态街区用固定伪随机布局，路线跟随 #RT / 转向类型。
#include "Config.h"

// 圆形可视区裁剪（圆屏半径约 233，中心 CX,CX）
static inline bool gtaVisible(int x, int y) {
  int dx = x - CX, dy = y - CX;
  return dx * dx + dy * dy <= 232 * 232;
}
static inline void gtaPixel(int x, int y, uint16_t c) {
  if (gtaVisible(x, y)) fbPixel(x, y, c);
}

// 固定伪随机（同一格子每次绘制一致，避免闪烁）
static uint32_t gtaHash(int x, int y) {
  uint32_t h = (uint32_t)(x * 374761393 + y * 668265263);
  h = (h ^ (h >> 13)) * 1274126177;
  return h ^ (h >> 16);
}

static void gtaDisc(int x, int y, int r, uint16_t c) {
  for (int dy = -r; dy <= r; dy++)
    for (int dx = -r; dx <= r; dx++)
      if (dx * dx + dy * dy <= r * r) gtaPixel(x + dx, y + dy, c);
}

// ---- 仿真实城市数据（与预览 CITY 共享同一套坐标）----
static const int WX[] = {300, 310, 294, 320, 300, 324, 306, 298};
static const int WY[] = {-20, 50, 120, 190, 260, 330, 400, 486};
static const int R0[] = {-20,158, 70,150, 150,164, 232,154, 300,162};
static const int R1[] = {-20,298, 80,290, 160,306, 232,296, 300,304};
static const int R2[] = {-20,412, 70,404, 150,416, 232,406, 300,414};
static const int R3[] = {112,-20, 108,80, 124,172, 114,258, 126,348, 116,486};
static const int R4[] = {178,-20, 174,90, 188,192, 176,292, 190,392, 180,486};
struct GRoad { const int *p; int n; };
static const GRoad ROADS[] = {{R0,5},{R1,5},{R2,5},{R3,6},{R4,6}};
static const int MAIN[] = {233,300, 234,262, 232,240, 236,195, 234,150, 238,105, 236,52};

static int cityEdgeX(int y) {
  if (y <= WY[0]) return WX[0];
  for (int i = 0; i < 7; i++)
    if (y <= WY[i + 1]) return WX[i] + (WX[i + 1] - WX[i]) * (y - WY[i]) / (WY[i + 1] - WY[i]);
  return WX[7];
}
static bool cityInPark(int x, int y) {
  static const int P[3][4] = {{48,58,92,88},{54,246,96,86},{244,228,52,52}};
  for (int i = 0; i < 3; i++) {
    const int *p = P[i];
    if (x > p[0] - 4 && x < p[0] + p[2] + 4 && y > p[1] - 4 && y < p[1] + p[3] + 4) return true;
  }
  return false;
}
static float citySegDist(int px, int py, int x0, int y0, int x1, int y1) {
  float dx = x1 - x0, dy = y1 - y0, L = dx * dx + dy * dy;
  float t = L ? ((px - x0) * dx + (py - y0) * dy) / L : 0;
  if (t < 0) t = 0; else if (t > 1) t = 1;
  float qx = x0 + t * dx, qy = y0 + t * dy;
  return sqrtf((float)(px - qx) * (px - qx) + (float)(py - qy) * (py - qy));
}
static bool cityNearRoad(int x, int y, int lim) {
  for (int r = 0; r < 5; r++) {
    const GRoad &g = ROADS[r];
    for (int i = 0; i < g.n - 1; i++)
      if (citySegDist(x, y, g.p[i*2], g.p[i*2+1], g.p[i*2+2], g.p[i*2+3]) < (float)lim) return true;
  }
  for (int i = 0; i < 6; i++)
    if (citySegDist(x, y, MAIN[i*2], MAIN[i*2+1], MAIN[i*2+2], MAIN[i*2+3]) < (float)(lim + 4)) return true;
  return false;
}
static void cityLine(const int *p, int n, int r, uint16_t c) {
  for (int i = 0; i < n - 1; i++) {
    int x0 = p[i*2], y0 = p[i*2+1], x1 = p[i*2+2], y1 = p[i*2+3];
    int len = (int)sqrtf((float)(x1-x0)*(x1-x0) + (float)(y1-y0)*(y1-y0));
    for (int k = 0; k <= len; k += 2) {
      int x = x0 + (x1 - x0) * k / max(len, 1), y = y0 + (y1 - y0) * k / max(len, 1);
      gtaDisc(x, y, r, c);
    }
  }
}

// 马里奥砖块楼：橙红砖墙 + 深色屋顶 + 亮色窗户
static void gtaBuilding(int bx, int by, int w, int d, int ht, uint32_t h) {
  int hw = w / 2, hd = d / 2;
  uint16_t wall = (h & 1) ? 0xD1A0 : 0xC426;      // 橙红 / 砖红
  uint16_t left = dim565(wall, 22), right = dim565(wall, 15);
  uint16_t roof = 0xE880;                          // 亮橙屋顶
  // 侧面
  for (int k = 0; k < ht; k++) {
    for (int i = -hw; i <= hw; i++) {
      int t = i + hw;
      gtaPixel(bx - hw + t / 2, by - hd + t / 2 + k, left);
      gtaPixel(bx + t / 2, by + hd - t / 2 + k, right);
    }
  }
  // 屋顶菱形
  for (int i = -hw; i <= hw; i++)
    for (int j = -hd; j <= hd; j++)
      if (abs(i) * hd + abs(j) * hw <= hw * hd) gtaPixel(bx + i, by - j - ht, roof);
  // 屋顶上一颗小窗（亮黄）
  if (ht > 10) gtaPixel(bx, by - ht - hd / 2, 0xFFE0);
}

// 问号方块（地图装饰）
static void gtaQuestion(int x, int y, int s) {
  for (int yy = 0; yy < s; yy++)
    for (int xx = 0; xx < s; xx++)
      gtaPixel(x + xx, y + yy, (xx == 0 || yy == 0 || xx == s-1 || yy == s-1) ? 0x9C40 : 0xFCA0);
  gtaPixel(x + s/2, y + 2, 0x8200); gtaPixel(x + s/2, y + 3, 0x8200);
  gtaPixel(x + s/2, y + 4, 0x8200); gtaPixel(x + s/2 - 1, y + 5, 0x8200);
  gtaPixel(x + s/2, y + 6, 0x8200);
}

// 旋转金币（路线装饰）
static void gtaCoin(int x, int y, uint32_t phase) {
  float w = fabsf(sinf(phase * 0.08f + x * 0.05f));
  int half = 1 + (int)(5 * w);
  for (int dy = -6; dy <= 6; dy++)
    for (int dx = -half; dx <= half; dx++)
      if (dx * dx + dy * dy * 1.3f <= 36)
        gtaPixel(x + dx, y + dy, dx < 0 ? 0xFFE8 : 0xFFC0);
}

// 街区底图：马里奥草原 + 绿地公园 + 右侧水关 + 有机土路 + 砖块楼 + 问号方块
static void gtaBaseMap(uint32_t phase) {
  // 草原底（明亮草绿）
  for (int y = 0; y < 466; y++)
    for (int x = 0; x < 466; x++) gtaPixel(x, y, 0x5E24);

  // 草地纹理（点状深浅）
  for (int gy = 6; gy < 466; gy += 11)
    for (int gx = 6; gx < 466; gx += 13)
      if (((gx / 13 + gy / 11) & 1) == 0) gtaPixel(gx, gy, 0x568A);

  // 绿地公园（深绿 + 灌木圆点）
  static const int PK[3][4] = {{48,58,92,88},{54,246,96,86},{244,228,52,52}};
  for (int i = 0; i < 3; i++) {
    const int *p = PK[i];
    for (int y = p[1]; y < p[1] + p[3]; y++)
      for (int x = p[0]; x < p[0] + p[2]; x++)
        gtaPixel(x, y, 0x2A81);
    for (int by = p[1] + 10; by < p[1] + p[3] - 6; by += 22)
      for (int bx = p[0] + 10; bx < p[0] + p[2] - 6; bx += 22) {
        gtaDisc(bx, by, 6, 0x07E0); gtaDisc(bx - 3, by - 2, 3, 0x0FE0);
      }
  }

  // 左下小水塘（椭圆 + 波浪）
  for (int y = 356; y < 396; y++)
    for (int x = 62; x < 116; x++) {
      float dx = (x - 89) / 27.0f, dy = (y - 376) / 20.0f;
      if (dx * dx + dy * dy <= 1.0f) gtaPixel(x, y, 0x5CBF);
    }

  // 右侧大片水域（马里奥水关：亮蓝 + 波浪白线），岸线随 phase 微微起伏
  for (int y = 0; y < 466; y++) {
    int ex = cityEdgeX(y);
    for (int x = max(ex, 0); x < 466; x++) gtaPixel(x, y, 0x5CBF);
    for (int x = max(ex - 3, 0); x < ex; x++) gtaPixel(x, y, 0x07FF);  // 浅水岸线
    int wave = (y + (int)(phase * 0.5f)) % 26;
    if (wave < 2) for (int x = ex + 12; x < ex + 80; x += 18) gtaPixel(x, y, 0x9FFF);
  }

  // 路网：土黄路面（深色描边 + 沙色路面）
  for (int r = 0; r < 5; r++) {
    cityLine(ROADS[r].p, ROADS[r].n, 5, 0xA880); cityLine(ROADS[r].p, ROADS[r].n, 4, 0xECC0);
  }
  cityLine(MAIN, 7, 9, 0xA880); cityLine(MAIN, 7, 7, 0xF7E0);  // 主干道更宽

  // 沿街砖块楼（避开水域/公园/道路）
  static const uint16_t BC[6] = {0,1,0,1,0,1};  // 供楼体配色索引（use h 低位亦可）
  for (int gy = 14; gy < 458; gy += 24) {
    for (int gx = 14; gx < 458; gx += 24) {
      if (gx > cityEdgeX(gy) - 8 || cityInPark(gx, gy) || cityNearRoad(gx, gy, 15)) continue;
      uint32_t h = gtaHash(gx, gy);
      if ((h & 7) < 2) continue;
      gtaBuilding(gx, gy, 13 + (h & 3) * 2, 10 + ((h >> 2) & 3) * 2, 7 + ((h >> 4) & 7) * 2, h);
    }
  }

  // 问号方块装饰（固定几处，不挡主干道）
  gtaQuestion(52, 132, 22);
  gtaQuestion(216, 356, 22);
}

// 导航路线：金色金币轨迹（深描边 + 亮黄主线 + 沿线金币 + 白色箭头）
// v1.4.20：路线改成贴着真实路网走的洋红折线（对齐 MotoNav 观感）。
// 移除金色粗线 / 高光中心线 / 流动金币 / 白色节点方块；没有真实路线数据时只画车标，
// 不再退回内置的竖直假路线。
static void gtaRoute(int pts[][2], int n, uint32_t phase) {
  (void)phase;
  const uint16_t EDGE = 0x2905, ROUTE = 0xE2D7;   // MotoNav 罪恶都市：深紫描边 + 洋红(#E65AB8)主线
  if (n >= 2) {
    for (int pass = 0; pass < 2; pass++) {
      uint16_t col = pass == 0 ? EDGE : ROUTE;
      int r = pass == 0 ? 5 : 3;
      for (int s = 0; s < n - 1; s++) {
        int x0 = pts[s][0], y0 = pts[s][1], x1 = pts[s+1][0], y1 = pts[s+1][1];
        int len = (int)sqrtf((float)(x1-x0)*(x1-x0) + (float)(y1-y0)*(y1-y0));
        for (int k = 0; k <= len; k++) {
          int x = x0 + (x1 - x0) * k / max(len, 1), y = y0 + (y1 - y0) * k / max(len, 1);
          gtaDisc(x, y, r, col);
        }
      }
    }
  }
  // 当前位置：白色三角车头标（App 已按车头朝上投影，故恒朝上）
  {
    int cxp = pts[0][0], cyp = pts[0][1];
    for (int k = 0; k < 18; k++) {
      float wd = k / 18.0f * 9.0f;
      int yy = cyp + 11 - k;
      for (int xx = cxp - (int)wd; xx <= cxp + (int)wd; xx++) {
        gtaPixel(xx, yy, C_WHITE); gtaPixel(xx, yy + 1, 0xC618);
      }
    }
    for (int dy = -12; dy <= 12; dy++)
      for (int dx = -12; dx <= 12; dx++) {
        int d2 = dx*dx + dy*dy;
        if (d2 <= 144 && d2 >= 100) gtaPixel(cxp + dx, cyp + dy, 0x07FF);
      }
  }
  // 终点旗杆
  int ex = pts[n-1][0], ey = pts[n-1][1];
  for (int k = 0; k < 26; k++) gtaPixel(ex, ey - k, C_WHITE);
  for (int k = 0; k < 15; k++) gtaPixel(ex + k, ey - 26 + k/2, C_RED);
}

// 外圈金色进度环
static void gtaRing(float p) {
  for (int a = -90; a < -90 + (int)(360 * constrain(p, 0.0f, 1.0f)); a++) {
    float r = a * PI / 180.0f;
    for (int w = 0; w < 6; w++)
      gtaPixel(CX + (int)(cosf(r) * (228 + w)), CX + (int)(sinf(r) * (228 + w)), 0xFCA0);
  }
}

// 路线点（自包含）
// v1.4.20：#RT 是「相对车的米制坐标」，按当前底图 mpp 投影成像素，
// 因此路线与底图永远同一比例、贴着真实路网走（含 viewZoom 缩放）。
// 没有真实路线时只返回车标一个点，绝不画内置竖直假路线。
static int gtaRoutePath(int pts[][2]) {
  if (nav.routeN >= 2) {
    float mpp = rmapCurrentMpp();
    for (int i = 0; i < nav.routeN; i++) {
      float forward = (float)nav.routePts[i][0], right = (float)nav.routePts[i][1];
      pts[i][0] = constrain((int)lroundf(CAR_X + right / mpp), 0, LCD_WIDTH - 1);
      pts[i][1] = constrain((int)lroundf(CAR_Y - forward / mpp), 0, LCD_HEIGHT - 1);
    }
    return nav.routeN;
  }
  pts[0][0] = CAR_X; pts[0][1] = CAR_Y;
  return 1;
}

// 马里奥风格导航绘制（供 drawHomePage / 导航页在有路线时调用）
// 解析距离字符串到米数："350m"->350, "1.2km"->1200, "18:42"等非距离->-1
static float gtaDistMeters(const char *s) {
  if (!s || !s[0]) return -1;
  const char *p = s;
  float v = atof(s);
  if (v <= 0) return -1;
  while (*p && ((*p >= '0' && *p <= '9') || *p == '.')) p++;
  if (*p == 'k' || *p == 'K') return v * 1000.0f;   // km
  if (*p == 'm' || *p == 'M') return v;             // m
  return -1;
}

void drawGtaNav(uint32_t phase) {
  // 只显示真实地图：有 iOS 推送的语义网格就渲染当前位置真实路网；
  // 没有就留黑底 + 提示文字（内置示意城市已停用，不再显示假地图）。
  // HUD 模式：隐藏底图只留导航提示（不画任何地图）。
  if (navcfg.hud) {
    for (int y = 0; y < LCD_HEIGHT; y++)
      for (int x = 0; x < LCD_WIDTH; x++) gtaPixel(x, y, C_BLACK);
  } else if (rmapReady && poseValid) {
    drawRealMapBase(phase);
  } else {
    for (int y = 0; y < LCD_HEIGHT; y++)
      for (int x = 0; x < LCD_WIDTH; x++) gtaPixel(x, y, C_BLACK);
    cjkText("等待手机推送真实地图", CX, 196, 2, 0xC618);
  }
  // 转弯倒计时光圈：距转弯点越近弧越短，<=0 消失（立即转弯）。以 120m 为满圈基准
  {
    float dm = gtaDistMeters(nav.dist);
    float prog = dm < 0 ? 0.35f : constrain(dm / 120.0f, 0.0f, 1.0f);
    if (dm >= 0 && dm <= 0.5f) prog = 0.0f;   // 到点了，灭圈提示转弯
    gtaRing(prog);
  }

  int pts[10][2] = {{0}};
  int n = gtaRoutePath(pts);
  gtaRoute(pts, n, phase);

  // === 顶部 HUD 分区（互不重叠）：状态行 y42 / 速度 y108 / km/h y138 ===
  // 大号速度下移，避免压住顶部状态行
  if (nav.speed >= 0) {
    char sp[12]; snprintf(sp, sizeof(sp), "%d", nav.speed);
    printCentered(sp, CX + 2, 110, 7, 0x0010);
    printCentered(sp, CX, 108, 7, C_WHITE);
    printCentered("km/h", CX, 138, 2, 0xE7EF);
  }
  // 限速圈（右上，与速度区分开）
  if (nav.limit > 0) {
    for (int a = 0; a < 360; a += 4) {
      float r = a * PI / 180.0f;
      gtaPixel(382 + (int)(cosf(r) * 18), 118 + (int)(sinf(r) * 18), C_RED);
    }
    char lm[8]; snprintf(lm, sizeof(lm), "%d", nav.limit);
    printCentered(lm, 383, 119, 3, 0x0010);
    printCentered(lm, 382, 118, 3, C_WHITE);
  }
  // 底部信息渐变遮罩，保证浅色底图上文字可读（风格决定强调色）
  uint16_t accent = mapColor(navcfg.style == 3 ? 1 : 2, nightNow());
  for (int y = 330; y < 466; y++) {
    uint16_t shade = dim565(0x0000, (uint32_t)(32 - (y - 330) * 32 / 136));
    for (int x = 0; x < 466; x++) if (gtaVisible(x, y)) fbPixel(x, y, shade);
  }
  // === 底部信息区重排（参考 Glimpse/Libre-Moto 分层，互不重叠、不压车标）===
  // 第一行 y≈374：转向箭头（转向提示开关可关）+ 大号剩余距离
  if (navcfg.turnHint) drawTurnArrow(150, 374, nav.turn, accent);
  if (nav.dist[0]) {
    printLeft(nav.dist, 238, 376, 6, 0x0010);
    printLeft(nav.dist, 236, 374, 6, C_WHITE);
  }
  // 第二行 y≈412：路名（清爽模式隐藏次要信息）
  if (nav.road[0] && !navcfg.clean) {
    char road[40];
    strncpy(road, nav.road, sizeof(road) - 1); road[sizeof(road) - 1] = 0;
    if (strlen(road) > 26) { road[25] = '.'; road[26] = '.'; road[27] = 0; }
    cjkText(road, CX, 410, 2, accent);
  }
  // 第三行 y≈440：当前时间
  printCentered(clk.synced ? clk.time : "--:--", CX, 440, 2, C_WHITE);
  // 第四行 y≈454：剩余里程（清爽模式隐藏）
  if (!navcfg.clean) {
    char km[24];
    snprintf(km, sizeof(km), "%.1f km", nav.dist[0] ? atof(nav.dist) / 1000.0f : 0.0f);
    printCentered(km, CX, 454, 1, 0xC618);
  }
  // 状态行不显示；电量居中置顶；导航页不画分页点（避免与底部信息挤在一起）
  drawBattery(221, 28);
}
