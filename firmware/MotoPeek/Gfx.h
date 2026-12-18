#pragma once
// MotoPeek 显示层：CO5300 QSPI + PSRAM 画布 + 基础绘图助手
#include "Config.h"
#include <Arduino_GFX_Library.h>
#include <esp_heap_caps.h>
#include "resources/BikeArt.h"
#include "resources/LogoArt.h"

Arduino_DataBus *bus = new Arduino_ESP32QSPI(
    LCD_CS, LCD_SCLK, LCD_SDIO0, LCD_SDIO1, LCD_SDIO2, LCD_SDIO3, true);
Arduino_CO5300 *panel = new Arduino_CO5300(
    bus, LCD_RESET, 0, LCD_WIDTH, LCD_HEIGHT, 6, 0, 0, 0);

// 画布内存放在 PSRAM，跳过库自带的内部 RAM 分配
class PeekCanvas : public Arduino_Canvas {
 public:
  PeekCanvas(int16_t w, int16_t h, Arduino_G *o) : Arduino_Canvas(w, h, o) {}
  void attach(uint16_t *f) { _framebuffer = f; }
};
PeekCanvas *gfx = new PeekCanvas(LCD_WIDTH, LCD_HEIGHT, panel);
uint16_t *fb = nullptr;

bool gfxInit() {
  if (!panel->begin(40000000)) return false;
  panel->setBrightness(app.brightness);
  size_t bytes = (size_t)LCD_WIDTH * LCD_HEIGHT * 2;
  fb = (uint16_t *)heap_caps_malloc(bytes, MALLOC_CAP_SPIRAM);
  if (!fb) return false;
  gfx->attach(fb);
  return gfx->begin(GFX_SKIP_OUTPUT_BEGIN);
}

void flushFrame() { gfx->flush(true); }

static inline void fbPixel(int x, int y, uint16_t c) {
  if ((unsigned)x >= LCD_WIDTH || (unsigned)y >= LCD_HEIGHT) return;
  fb[(int32_t)y * LCD_WIDTH + x] = c;
}
static inline void fbClear(uint16_t c) {
  for (int i = 0; i < LCD_WIDTH * LCD_HEIGHT; i++) fb[i] = c;
}

void printCentered(const String &s, int x, int y, int size, uint16_t color) {
  gfx->setTextSize(size);
  gfx->setTextColor(color);
  gfx->setCursor(x - (int)s.length() * 6 * size / 2, y);
  gfx->print(s);
}
void printLeft(const String &s, int x, int y, int size, uint16_t color) {
  gfx->setTextSize(size);
  gfx->setTextColor(color);
  gfx->setCursor(x, y);
  gfx->print(s);
}

// ---- u8g2 中文字体助手：yTop 是文字顶部，内部换算成基线 ----
// cubic11 字体实测 delta_x（LSB-first 解码 u8g2_font_cubic11_h_cjk）：
//   中文/全角标点(CJK) = 14px；ASCII 可打印字符 = 4~10px 变宽。
// 之前统一按 7/11/12 估算会低估，居中起点算得偏右（字数越多偏移越大）。
// 现用实测 advance 表，与 GFX 绘制时的 cursor_x += textsize * delta_x 完全一致。
// 实测分组（LSB-first 解码字体逐字统计）：
// 7={#$&-023456789=?BCEFJ...} 8={%+/...ADGHNOQTUVY...} 10={MWw}
static inline int asciiAdvance(unsigned char c) {
  if (c < 0x20 || c > 0x7E) return 6;
  // 精确查表分组
  if (c==' '||c=='!'||c=='\''||c==','||c=='.'||c==':'||c==';'||c=='I'||c=='`'||c=='i'||c=='l') return 4;
  if (c=='r'||c=='t') return 5;
  if (c=='m'||c=='w'||c=='M'||c=='W') return 10;
  if (c=='%'||c=='+'||c=='/'||c=='<'||c=='>'||c=='@'||c=='\\'||c=='{'||c=='}'||
     c=='A'||c=='D'||c=='G'||c=='H'||c=='N'||c=='O'||c=='Q'||c=='T'||c=='U'||c=='V'||c=='Y') return 8;
  if (c=='#'||c=='$'||c=='&'||c=='-'||c=='0'||c=='2'||c=='3'||c=='4'||c=='5'||c=='6'||c=='7'||c=='8'||c=='9'||
     c=='='||c=='?'||c=='B'||c=='C'||c=='E'||c=='F'||c=='J'||c=='K'||c=='L'||c=='P'||c=='R'||c=='S'||c=='X'||c=='Z'||c=='_'||c=='~') return 7;
  return 6;  // 其余小写与标点 = 6
}
int cjkWidth(const char *s, int size) {
  int w = 0;
  const unsigned char *p = (const unsigned char *)s;
  while (*p) {
    if (*p < 0x80) { w += asciiAdvance(*p); p += 1; }
    else if ((*p & 0xE0) == 0xC0) { w += 6; p += 2; }    // 2字节 UTF-8（如 é）：窄字符 ~6px
    else if ((*p & 0xF0) == 0xE0) { w += 14; p += 3; }   // 3字节 UTF-8：中文/全角标点 = 14px
    else if ((*p & 0xF8) == 0xF0) { w += 14; p += 4; }   // 4字节（emoji 等，字体多无字形，按全角估）
    else { w += 6; p += 1; }
  }
  return w * size;
}
void cjkText(const char *s, int x, int yTop, int size, uint16_t color, bool center = true) {
  gfx->setFont(u8g2_font_cubic11_h_cjk);
  gfx->setUTF8Print(true);
  gfx->setTextSize(size);
  gfx->setTextColor(color);
  gfx->setCursor(center ? x - cjkWidth(s, size) / 2 : x, yTop + 12 * size);
  gfx->print(s);
  gfx->setFont();
  gfx->setUTF8Print(false);
}

// k: 0~32，32 = 原样
static inline uint16_t dim565(uint16_t c, uint32_t k) {
  uint32_t r = (c >> 11) & 31, g = (c >> 5) & 63, b = c & 31;
  return (uint16_t)(((r * k >> 5) << 11) | ((g * k >> 5) << 5) | (b * k >> 5));
}
static inline uint16_t blend565(uint16_t a, uint16_t b, uint32_t k) {  // k:0~32 -> a 的权重
  uint32_t ar = (a >> 11) & 31, ag = (a >> 5) & 63, ab = a & 31;
  uint32_t br = (b >> 11) & 31, bg = (b >> 5) & 63, bb = b & 31;
  return (uint16_t)((((ar * k + br * (32 - k)) >> 5) << 11) |
                    (((ag * k + bg * (32 - k)) >> 5) << 5) |
                    (((ab * k + bb * (32 - k)) >> 5)));
}

// 抗锯齿实心圆（直接写画布）
void aaDisc(int cx, int cy, int r, uint16_t c) {
  for (int y = -r - 1; y <= r + 1; y++) {
    for (int x = -r - 1; x <= r + 1; x++) {
      float d = sqrtf((float)x * x + (float)y * y) - (float)r;
      if (d > 1.0f) continue;
      uint16_t col = d < -0.5f ? c : blend565(c, C_BLACK, (uint32_t)(32.0f * (1.0f - d) / 1.5f));
      fbPixel(cx + x, cy + y, col);
    }
  }
}

// 电量：图标 + 百分比，可放在任意页顶部（x0,y0 为电池框左上角）
// 充电时：整块变青色 + 电池框内叠加白色闪电，一眼看出正在充电
void drawBattery(int x0, int y0) {
  if (app.battery < 0) return;
  uint16_t c = app.charging ? 0x7FF8 : app.battery > 50 ? C_LIME : app.battery >= 20 ? C_ORANGE : C_RED;
  const int W = 24, H = 12;
  gfx->drawRoundRect(x0, y0, W, H, 3, c);
  gfx->fillRect(x0 + W, y0 + 3, 2, H - 6, c);
  int fw = (W - 6) * constrain(app.battery, 0, 100) / 100;
  if (fw > 0) gfx->fillRect(x0 + 3, y0 + 3, fw, H - 6, c);
  if (app.charging) {
    // 白色闪电点阵（9 行 [起始列, 宽度]），画在电池框内，充电常亮
    static const uint8_t bolt[9][2] = {
      {3,2},{2,2},{1,2},{2,2},{1,2},{0,2},{1,2},{0,2},{0,1}
    };
    for (int r = 0; r < 9; r++)
      gfx->fillRect(x0 + 8 + bolt[r][0], y0 + 1 + r, bolt[r][1], 1, 0xFFFF);
  }
  char pct[8]; snprintf(pct, sizeof(pct), "%d%%", app.battery);
  printLeft(pct, x0 + W + 7, y0 - 1, 1, c);
}

// 最近邻缩放位图，0x0000 视为透明
void blitScaled(const uint16_t *src, int sw, int sh, int cx, int cy,
                int dw, int dh, uint32_t dim = 32) {
  if (dw <= 0 || dh <= 0) return;
  int x0 = cx - dw / 2, y0 = cy - dh / 2;
  for (int y = 0; y < dh; y++) {
    int sy = y * sh / dh;
    if (sy >= sh) sy = sh - 1;
    const uint16_t *row = src + (int32_t)sy * sw;
    int py = y0 + y;
    if ((unsigned)py >= LCD_HEIGHT) continue;
    for (int x = 0; x < dw; x++) {
      int sx = x * sw / dw;
      if (sx >= sw) sx = sw - 1;
      uint16_t c = row[sx];
      if (!c) continue;
      fbPixel(x0 + x, py, dim == 32 ? c : dim565(c, dim));
    }
  }
}

// ---- 外圈 24 段饱满灯带（与老 NAV BootAnimation 同款画法）----
// 关键：连续带宽度抗锯齿线段 + 通道取大(lighter)叠加 + 段间微重叠消缝。
// 旧的 drawRainbowRing 是每 2° 打一个点，半径 223 时点距 ~8px，看着稀疏发暗。
static inline float rainClamp01(float n) { return n < 0 ? 0 : n > 1 ? 1 : n; }
static inline uint16_t rainRgb565(uint32_t c, float gain = 1.f) {
  int r = (int)(((c >> 16) & 255) * gain);
  int g = (int)(((c >> 8) & 255) * gain);
  int b = (int)((c & 255) * gain);
  if (r > 255) r = 255; if (g > 255) g = 255; if (b > 255) b = 255;
  if (r < 0) r = 0; if (g < 0) g = 0; if (b < 0) b = 0;
  return (uint16_t)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
}
static inline void fbLight(int x, int y, uint16_t c) {
  if ((unsigned)x >= LCD_WIDTH || (unsigned)y >= LCD_HEIGHT) return;
  uint16_t old = fb[(int32_t)y * LCD_WIDTH + x];
  uint16_t r = (old & 0xF800) > (c & 0xF800) ? old & 0xF800 : c & 0xF800;
  uint16_t g = (old & 0x07E0) > (c & 0x07E0) ? old & 0x07E0 : c & 0x07E0;
  uint16_t b = (old & 0x001F) > (c & 0x001F) ? old & 0x001F : c & 0x001F;
  fb[(int32_t)y * LCD_WIDTH + x] = r | g | b;
}
static inline void rainLine(float ax, float ay, float bx, float by,
                            float width, uint32_t color, float gain) {
  float vx = bx - ax, vy = by - ay, den = vx * vx + vy * vy;
  float r = width * .5f;
  int x0 = (int)floorf(fminf(ax, bx) - r - 1), x1 = (int)ceilf(fmaxf(ax, bx) + r + 1);
  int y0 = (int)floorf(fminf(ay, by) - r - 1), y1 = (int)ceilf(fmaxf(ay, by) + r + 1);
  for (int y = y0; y <= y1; ++y) for (int x = x0; x <= x1; ++x) {
    float t = den > 0 ? rainClamp01(((x - ax) * vx + (y - ay) * vy) / den) : 0;
    float dx = x - ax - t * vx, dy = y - ay - t * vy;
    float a = rainClamp01(r + .5f - sqrtf(dx * dx + dy * dy));
    if (a > 0) fbLight(x, y, rainRgb565(color, gain * a));
  }
}
static inline void rainArc(float cx, float cy, float radius, float start,
                           float end, float width, uint32_t color, float gain) {
  const float rad = .01745329252f;
  for (float a = start; a < end; a += 3) {
    float b = fminf(a + 3, end);
    rainLine(cx + cosf(a * rad) * radius, cy + sinf(a * rad) * radius,
             cx + cosf(b * rad) * radius, cy + sinf(b * rad) * radius,
             width, color, gain);
  }
}
// 24 段五彩跑马灯；dim:0~32 渐亮，phase 流动相位
void drawRainbowRing(int radius, int width, uint32_t dim, int phase) {
  static const uint32_t RAIN[12] = {
    0xFF0000, 0xFF8900, 0xFFFF00, 0xACFF00, 0x00FF00, 0x00D294,
    0x00FFFF, 0x00A1FF, 0x0000FF, 0x5200FF, 0xFF00FF, 0xFF0083
  };
  float gain = (float)dim / 32.0f;
  if (gain > 1.f) gain = 1.f;
  for (int i = 0; i < 24; ++i) {
    float a0 = -90 + i * 15.f, a1 = a0 + 15.6f;   // 微重叠消缝
    rainArc(CX, CX, (float)radius, a0, a1, (float)width,
            RAIN[((i + phase) % 12 + 12) % 12], gain);
  }
}

// 大号字标（逐字点亮，字宽 6*size，字间距 2*size）
void drawWord(const char *word, int size, uint16_t color, int topY, float reveal) {
  int n = (int)strlen(word);
  int w = n * 8 * size - 2 * size;
  int x0 = CX - w / 2;
  for (int i = 0; i < n; i++) {
    float lit = reveal * n - i;
    if (lit <= 0) continue;
    uint16_t c = lit >= 1 ? color : dim565(color, (uint32_t)(32 * lit));
    gfx->setTextSize(size);
    gfx->setTextColor(c);
    gfx->setCursor(x0 + i * 8 * size, topY);
    gfx->print(word[i]);
  }
}
