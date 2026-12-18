#pragma once
// MotoPeek 开机动画：3 秒一体式（BENDA 上 / 摩托中 / ROCK300 逐字点亮 + 外圈彩虹环）
#include "Gfx.h"

void playBootAnim() {
  const uint32_t DURATION = 3000, FRAME_MS = 50;
  uint32_t start = millis();
  while (millis() - start < DURATION) {
    uint32_t frameAt = millis();
    uint32_t ms = frameAt - start;
    float t = (float)ms / (float)DURATION;
    float e = 1.0f - powf(1.0f - t, 2.2f);          // ease-out 放大
    uint32_t dim = (uint32_t)(32.0f * fminf(1.0f, t * 3.0f));
    if (dim < 1) dim = 1;

    fbClear(C_BLACK);
    drawRainbowRing(227, 8, 32, (int)(t * 24.0f));   // 与老 NAV 一致：满亮、宽 8、24 段连续灯带

    // 上方 BENDA 官网 LOGO：中心 (233,96)，高度 24→64
    int lh = (int)(24 + 40 * e);
    int lw = lh * LogoArt::W / LogoArt::H;
    blitScaled(LogoArt::pixels, LogoArt::W, LogoArt::H, 233, 96, lw, lh, dim);

    // 中间摩托：中心 (233,236)，Q8 缩放 48→256
    int q = 48 + (int)(208 * e);
    int bw = BikeArt::W * q / 256, bh = BikeArt::H * q / 256;
    blitScaled(BikeArt::pixels, BikeArt::W, BikeArt::H, 233, 236, bw, bh, dim);

    // 下方 ROCK300：逐字点亮
    drawWord("ROCK300", 5, C_LIME, 330, t * 8.0f);

    flushFrame();
    uint32_t spent = millis() - frameAt;
    if (spent < FRAME_MS) delay(FRAME_MS - spent);
  }
  fbClear(C_BLACK);
  flushFrame();
}
