#pragma once
// MotoPeek 超级马里奥风格主页：蓝天 + 飘云 + 砖块地面 + 问号方块 + 旋转金币 + 水管 + 像素大时钟。
// 纯 framebuffer 绘制，phase 用于云/金币动画。时钟取 clk.time / clk.date。
#include "Config.h"

// 圆形可视区裁剪
static inline bool mhVisible(int x, int y) {
  int dx = x - CX, dy = y - CX;
  return dx * dx + dy * dy <= 232 * 232;
}
static inline void mhPixel(int x, int y, uint16_t c) {
  if (mhVisible(x, y)) fbPixel(x, y, c);
}
static void mhRect(int x, int y, int w, int h, uint16_t c) {
  for (int yy = y; yy < y + h; yy++)
    for (int xx = x; xx < x + w; xx++) mhPixel(xx, yy, c);
}
static void mhDisc(int cx, int cy, int r, uint16_t c) {
  for (int y = -r; y <= r; y++)
    for (int x = -r; x <= r; x++)
      if (x * x + y * y <= r * r) mhPixel(cx + x, cy + y, c);
}

// 一朵像素白云（多个圆角块拼成）
static void mhCloud(int x, int y, uint32_t phase, uint16_t c) {
  mhDisc(x, y, 16, c);
  mhDisc(x + 18, y + 3, 12, c);
  mhDisc(x - 17, y + 4, 11, c);
  mhRect(x - 20, y, 42, 14, c);
}

// 经典问号方块：金黄底 + 深色描边 + 白色 "?"
static void mhQuestionBlock(int x, int y, int s) {
  const uint16_t GOLD = 0xFCA0, EDGE = 0x9C40, DARK = 0x8200;
  mhRect(x, y, s, s, EDGE);
  mhRect(x + 2, y + 2, s - 4, s - 4, GOLD);
  // 四角铆钉
  mhPixel(x + 3, y + 3, 0x2104); mhPixel(x + s - 4, y + 3, 0x2104);
  mhPixel(x + 3, y + s - 4, 0x2104); mhPixel(x + s - 4, y + s - 4, 0x2104);
  // "?" 用 5x7 点阵手绘
  static const uint8_t q[7][5] = {
    {0,1,1,1,0},{1,0,0,0,1},{0,0,0,0,1},{0,0,1,1,0},
    {0,0,1,0,0},{0,0,0,0,0},{0,0,1,0,0}
  };
  int ox = x + (s - 5) / 2, oy = y + (s - 7) / 2;
  for (int r = 0; r < 7; r++)
    for (int c2 = 0; c2 < 5; c2++)
      if (q[r][c2]) mhPixel(ox + c2, oy + r, DARK);
}

// 旋转金币：随 phase 宽度变化模拟翻转
static void mhCoin(int x, int y, uint32_t phase) {
  float w = fabsf(sinf(phase * 0.08f + x * 0.05f));  // 0..1
  int half = 2 + (int)(8 * w);
  const uint16_t GOLD = 0xFFC0, HI = 0xFFE8, LO = 0xC980;
  for (int dy = -9; dy <= 9; dy++) {
    for (int dx = -half; dx <= half; dx++) {
      if (dx * dx + (dy * dy) * 1.3f > 81) continue;
      uint16_t c = (dx < -half / 2) ? LO : (dx < 1 ? HI : GOLD);
      mhPixel(x + dx, y + dy, c);
    }
  }
  // 中间竖线
  mhRect(x - 1, y - 6, 2, 12, LO);
}

// 绿色水管
static void mhPipe(int x, int y, int w, int h) {
  const uint16_t G = 0x07C0, GD = 0x05A0, GL = 0x0FE0;
  // 管口（顶部 wider）
  mhRect(x - 3, y, w + 6, 12, GL);
  mhRect(x - 3, y + 10, w + 6, 3, GD);
  // 管身
  mhRect(x, y + 12, w, h - 12, G);
  mhRect(x, y + 12, 3, h - 12, GL);
  mhRect(x + w - 4, y + 12, 4, h - 12, GD);
}

// 蘑菇（红白点）：x 中心，y 柄底
static void mhMushroom(int x, int y) {
  const uint16_t RED = 0xF018, WHT = 0xFFFF, STEM = 0xFFE0, EDGE = 0x8808;
  mhDisc(x, y - 10, 14, RED);
  mhDisc(x - 5, y - 12, 4, WHT);
  mhDisc(x + 6, y - 13, 4, WHT);
  mhDisc(x + 1, y - 18, 3, WHT);
  mhRect(x - 14, y - 10, 28, 3, EDGE);
  mhRect(x - 9, y - 11, 18, 11, STEM);
}

// 经典 FC 马里奥（面朝右）：x 中心，footY 脚底，jump 0..1 跳跃高度
// 配色按参考图：红帽/红衣红裤 / 橙脸橙手 / 棕黄发须 / 棕鞋
static void mhMario(int x, int footY, float jump) {
  const uint16_t RED = 0xD808, RED_D = 0xA804, ORG = 0xFD29, HAIR = 0x8C41;
  const uint16_t SHOE = 0x6C21, BLACK = 0x0000, GOLD = 0xFCA0;
  int hy = footY - 63 - (int)(jump * 34);
  auto px = [&](int gx, int gy, int w, int hh, uint16_t c) {
    mhRect(x + gx * 3, hy + gy * 3, w * 3, hh * 3, c);
  };
  // 红帽：帽身 + 向右长帽檐
  px(-5, 0, 8, 2, RED); px(-6, 2, 10, 2, RED); px(-7, 4, 15, 1, RED_D);
  // 头发（左鬓）+ 橙脸 + 右侧鼻/脸
  px(-6, 5, 3, 4, HAIR); px(-3, 5, 7, 4, ORG); px(4, 6, 3, 3, ORG);
  // 眼睛（1只黑）+ 大鼻子（右突）
  px(0, 6, 1, 2, BLACK); px(5, 7, 3, 2, ORG);
  // 络腮胡（棕黄，覆盖脸下半 + 右脸颊）
  px(-5, 8, 4, 2, HAIR); px(-1, 9, 4, 1, HAIR); px(4, 8, 4, 2, HAIR);
  // 红上衣 + 棕黄手臂 + 红背带裤（黄扣）
  px(-5, 10, 10, 3, RED); px(-6, 11, 2, 4, HAIR); px(4, 11, 2, 4, HAIR);
  px(-4, 12, 2, 2, RED); px(2, 12, 2, 2, RED);
  px(-3, 13, 1, 1, GOLD); px(3, 13, 1, 1, GOLD); px(-4, 14, 8, 4, RED);
  // 橙色手（跳起上举顶方块）
  if (jump > 0.45f) { px(-7, 10, 3, 3, ORG); px(5, 9, 3, 3, ORG); }
  else { px(-7, 13, 3, 2, ORG); px(5, 12, 3, 2, ORG); }
  // 腿（棕黄）+ 棕鞋
  px(-4, 18, 3, 2, HAIR); px(1, 18, 3, 2, HAIR);
  px(-5, 20, 5, 1, SHOE); px(0, 20, 5, 1, SHOE);
}

// 马里奥风格主页
static uint16_t mhSkyRow[LCD_HEIGHT];
static bool mhSkyReady = false;
void drawMarioHome(uint32_t phase) {
  // 天空渐变（亮蓝 -> 深蓝）：按行预计算，避免每帧 21 万次 blend565
  if (!mhSkyReady) {
    for (int y = 0; y < LCD_HEIGHT; y++) mhSkyRow[y] = blend565(0x5CFF, 0x0439, (uint32_t)(y * 32 / LCD_HEIGHT));
    mhSkyReady = true;
  }
  for (int y = 0; y < LCD_HEIGHT; y++) {
    uint16_t c = mhSkyRow[y];
    for (int x = 0; x < LCD_WIDTH; x++) mhPixel(x, y, c);
  }
  // 太阳
  mhDisc(388, 92, 30, 0xFFE0);
  mhDisc(388, 92, 24, 0xFFF8);
  // 飘云（缓慢移动，循环）
  int c1 = (int)(phase * 0.6f) % 560 - 60;
  int c2 = (int)(phase * 0.35f + 280) % 560 - 60;
  mhCloud(c1, 118, phase, 0xFFFF);
  mhCloud(c2, 76, phase, 0xEFFF);

  // 远景绿色山丘
  for (int x = 0; x < 466; x++) {
    int hh = 22 + (int)(22 * sinf(x * 0.018f));
    for (int y = 310 - hh; y < 358; y++) mhPixel(x, y, 0x1660);
  }

  // 砖块地面（顶面 y=358：角色站在地面线上，不埋进砖墙）
  const uint16_t BRICK = 0xC426, MORTAR = 0x6A20;
  for (int y = 358; y < 466; y++) {
    for (int x = 0; x < 466; x++) mhPixel(x, y, BRICK);
  }
  // 砖缝
  for (int y = 358; y < 466; y += 18) {
    for (int x = 0; x < 466; x++) mhPixel(x, y, MORTAR);
    for (int x = ((y - 358) / 18) % 2 ? 0 : 22; x < 466; x += 44)
      for (int k = 0; k < 18; k++) mhPixel(x, y + k, MORTAR);
  }
  // 草地顶边
  mhRect(0, 354, 466, 5, 0x2AC0);

  // === 经典马里奥场景：地面线 y=358，马里奥在左边顶金币，水管在右，蘑菇来回走 ===
  mhPipe(392, 282, 46, 76);        // 水管：右侧地面
  // 蘑菇：地面上左右来回移动
  int mushX = 250 + (int)(90 * (0.5f + 0.5f * sinf(phase * 0.09f)));
  mhMushroom(mushX, 354);
  mhCoin(300, 300, phase);         // 空中装饰金币
  mhCoin(336, 300, phase + 20);
  // 顶金币动画：约 30 帧一轮
  int ph = (int)(phase % 30);
  float jump = 0.0f;
  if      (ph >= 8  && ph <= 15) jump = (ph - 7) / 8.0f;    // 起跳
  else if (ph >= 16 && ph <= 23) jump = (24 - ph) / 8.0f;   // 下落
  bool bump = (ph >= 15 && ph <= 17);                        // 顶到方块
  int qy = 232 - (bump ? 5 : 0);
  mhQuestionBlock(102, qy, 36);    // 马里奥头顶正上方的问号方块
  if (ph >= 15 && ph <= 25) {      // 顶出的金币：上飘消散
    float f = (ph - 15) / 10.0f;
    mhCoin(120, qy - 8 - (int)(f * 26), phase);
  }
  mhMario(120, 358, jump);         // 马里奥：站左边地面，原地起跳顶方块

  // 顶部连接状态 / 电量
  // 状态行不显示；电量居中置顶
  drawBattery(221, 28);

  // 像素大时钟（白字 + 深色描边阴影）
  const char *tm = clk.synced ? clk.time : "--:--";
  printCentered(tm, CX + 3, 148, 9, 0x0010);   // 阴影
  printCentered(tm, CX, 145, 9, C_WHITE);      // 主体
  // 日期
  if (clk.date[0]) printCentered(clk.date, CX, 118, 2, 0x5CFF);

  // 底部：MOTOPEEK 标识 + 分页点
  printCentered("MOTOPEEK WORLD", CX, 432, 2, 0xFFE0);
  drawPageDots();
}
