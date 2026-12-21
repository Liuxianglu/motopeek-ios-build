#pragma once
// v1.5.15 车道级透视画面（仅「原版」themeIdx=0 启用）
// 用户指定：全屏车头朝前的透视车道，替代俯视底图；其它主题完全不变。
// 摩托网页路线本身没有真实车道数据（MotoNav 官方也注明），这里按下一个
// 转向动作（navDir/navDist）生成 4 条示意车道：虚线向前流动、推荐车道高亮、
// 弯道随转向弯曲。真实车道仍走高德 #j 的二维车道条，两者互不干扰。

#define LANEV_N 4

// 透视：t=0 是车前近端（屏幕下方），t=1 收束到屏幕上方消失点
static inline float laneVY(float t) { return 430.0f - 320.0f * t; }
// 单条车道宽度：近端约 76px，远端约 7px，近大远小
static inline float laneVW(float t) { float u = 1.0f - t; return 7.0f + 69.0f * u * u * u; }

// 转向方向：-1 左 / 0 直 / +1 右。T（掉头）按左侧处理。
static inline int laneVTurn() {
  if (navDir == "L" || navDir == "SL" || navDir == "LL" || navDir == "T") return -1;
  if (navDir == "R" || navDir == "SR" || navDir == "RR") return 1;
  return 0;
}

// 某条车道边界在屏幕上的 x。lane 可以是 0..4 的整数边界，也可以是 ±0.55 的路面外沿。
static inline float laneVX(float t, float lane) {
  // 越接近路口弯得越急；远处先缓缓偏，避免整条路一起横移。
  float urgency = navDist <= 150 ? 1.0f : (navDist <= 400 ? 0.7f : 0.4f);
  float bend = laneVTurn() * 58.0f * t * t * urgency;
  return CX + bend + (lane - 1.5f) * laneVW(t);
}

void drawLanePerspective() {
  gfx->fillScreen(C_BLACK);
  const uint16_t road = blendF(C_BLACK, 0x3186, 42);   // 深蓝灰路面，白色车道线才清楚
  const uint16_t mark = C_WHITE;
  const int rec = laneVTurn() < 0 ? 0 : (laneVTurn() > 0 ? LANEV_N - 1 : 1);

  // 路面 + 推荐车道淡色带。12 段梯形足够平滑，帧开销可控。
  const int SEG = 12;
  uint16_t hi = blendF(road, 0x07E0, 30);
  for (int i = 0; i < SEG; i++) {
    float t0 = (float)i / SEG, t1 = (float)(i + 1) / SEG;
    float y0 = laneVY(t0), y1 = laneVY(t1);
    float l0 = laneVX(t0, -0.55f), r0 = laneVX(t0, LANEV_N - 1 + 0.55f);
    float l1 = laneVX(t1, -0.55f), r1 = laneVX(t1, LANEV_N - 1 + 0.55f);
    gfx->fillTriangle(l0, y0, r0, y0, l1, y1, road);
    gfx->fillTriangle(r0, y0, r1, y1, l1, y1, road);
    float a0 = laneVX(t0, rec), b0 = laneVX(t0, rec + 1);
    float a1 = laneVX(t1, rec), b1 = laneVX(t1, rec + 1);
    gfx->fillTriangle(a0, y0, b0, y0, a1, y1, hi);
    gfx->fillTriangle(b0, y0, b1, y1, a1, y1, hi);
  }

  // 3 条分隔虚线，相位随车速向前流动，产生「路在往前走」的观感。
  float phase = fmodf(millis() * (0.004f + posKmh * 0.00004f), 1.0f);
  for (int b = 0; b < LANEV_N - 1; b++) {
    float lane = b + 0.5f;
    for (int k = 0; k < 8; k++) {
      float t0 = (k + phase) / 8.0f;
      if (t0 >= 1.0f) continue;
      float t1 = t0 + 0.072f;
      if (t1 > 1.0f) t1 = 1.0f;
      thickLine(laneVX(t0, lane), laneVY(t0), laneVX(t1, lane), laneVY(t1),
                fmaxf(1.0f, 5.0f * (1.0f - t0)), mark);
    }
  }

  // 远处的大转向箭头（示意下一个路口）
  float ay = laneVY(0.80f), ax = CX + laneVTurn() * 26.0f;
  if (laneVTurn() < 0) {
    thickLine(ax + 18, ay + 14, ax - 12, ay + 14, 6, C_YELLOW);
    arrowHead(ax - 12, ay + 14, 180, 12, C_YELLOW);
  } else if (laneVTurn() > 0) {
    thickLine(ax - 18, ay + 14, ax + 12, ay + 14, 6, C_YELLOW);
    arrowHead(ax + 12, ay + 14, 0, 12, C_YELLOW);
  } else {
    thickLine(ax, ay + 26, ax, ay - 8, 6, C_YELLOW);
    arrowHead(ax, ay - 8, 0, 12, C_YELLOW);
  }

  // 车标恒朝屏幕上方，落在车道近端（比俯视图的 MAP_PY 更靠下）
  drawPlayer(CX, 398);
}
