#pragma once
// MotoPeek 页面层：三页 UI、分页点、触摸手势
#include "BleLink.h"
#include <Wire.h>
#include "TouchDrvCSTXXX.hpp"

TouchDrvCST92xx touch;
bool touchOK = false;
volatile bool touchIrq = false;
bool touchDown = false;
int16_t touchX0 = 0, touchY0 = 0, touchX1 = 0, touchY1 = 0;
uint32_t touchLastSeen = 0;
bool swipeActive = false;
static bool musicTapArmed = false;   // 起点落在音乐键上：本轮优先当点按，提高横滑阈值防吞点击

// ---- 跟手翻页引擎 ----
// 手指按住横向滑动时，当前页画面实时跟随手指平移；松手后按位移决定切换或回弹。
// snapA = 起点旧页快照；snapB = 相邻目标页快照（拖动一开始就离屏渲染好：
// 露出区显示真实目标页而不是黑边；提交时不再重画/重刷，杜绝"闪屏两下"）。
static uint16_t *snapA = nullptr;
static uint16_t *snapB = nullptr;
static bool snapBValid = false;      // snapB 是否已渲染好目标页
static int  dragTarget = 0;          // 当前目标页（随滑动方向可变）
static bool dragActive = false;      // 已进入横滑跟手（区别于普通点按）
static int  dragPos = 0;             // 当前画面位移：>0 右移(看上一页) <0 左移(看下一页)
static bool animActive = false;      // 松手后的收尾/回弹动画
static int  animFrom = 0, animTo = 0;
static uint32_t animStart = 0;
static const uint32_t ANIM_MS = 140;
static const int DRAG_COMMIT = 85;   // 松手提交阈值(px)，约屏宽 1/5（原110太大，小幅滑动总被判回弹）

static uint16_t *snapBuffer(uint16_t **slot) {
  if (!*slot) *slot = (uint16_t *)heap_caps_malloc(
      (size_t)LCD_WIDTH * LCD_HEIGHT * 2, MALLOC_CAP_SPIRAM);
  return *slot;
}

// 以 pos 为旧页位移，把旧页/新页拼接到 fb；newF=null 时露出区填背景。
// 用整段 memcpy + 两端补边，避免逐像素判断（跟手帧率关键）。
static void renderSlide(int pos, uint16_t *oldF, uint16_t *newF) {
  if (!fb) return;
  const int W = LCD_WIDTH;
  if (!oldF) { fbClear(0x0000); return; }
  pos = constrain(pos, -W, W);
  // 新页紧邻旧页另一侧：旧页右移(pos>0)新页从左侧进；左移(pos<0)新页从右侧进
  for (int y = 0; y < LCD_HEIGHT; y++) {
    uint16_t *dst = fb + (int32_t)y * W;
    uint16_t *o = oldF + (int32_t)y * W;
    uint16_t *n = newF ? newF + (int32_t)y * W : nullptr;
    if (pos >= 0) {
      // 旧页右移 pos：dst[pos..W-1] = old[0..W-pos-1]，左侧 [0..pos-1] 露出新页/背景
      int keep = W - pos;
      if (keep > 0) memcpy(dst + pos, o, (size_t)keep * 2);
      if (pos > 0) {
        if (n) memcpy(dst, n + (W - pos), (size_t)pos * 2);
        else   for (int x = 0; x < pos; x++) dst[x] = 0x0000;
      }
    } else {
      // 旧页左移 -pos：dst[0..W+pos-1] = old[-pos..W-1]，右侧露出新页/背景
      int w = -pos, keep = W - w;
      if (keep > 0) memcpy(dst, o + w, (size_t)keep * 2);
      if (n) memcpy(dst + keep, n, (size_t)w * 2);
      else   for (int x = keep; x < W; x++) dst[x] = 0x0000;
    }
  }
}

void IRAM_ATTR onTouchIrq() { touchIrq = true; }

void touchInit() {
  touch.setPins(TP_RESET, TP_INT);
  touchOK = touch.begin(Wire, 0x5A, IIC_SDA, IIC_SCL);
  Serial.println(touchOK ? "MotoPeek: touch ok" : "MotoPeek: touch not found");
  if (touchOK) attachInterrupt(TP_INT, onTouchIrq, FALLING);
}

// ---------- 通用小组件 ----------
void drawPageDots() {
  for (int i = 0; i < PAGE_COUNT; i++) {
    bool on = app.page == i;
    aaDisc(CX + (i - 1) * 20 - 10, 444, 4, on ? C_WHITE : 0x4208);
  }
}

void drawStatusLine() {
  char buf[64];
  if (app.connected) snprintf(buf, sizeof(buf), "PHONE  %s", app.authed ? "LINKED" : "ONLINE");
  else snprintf(buf, sizeof(buf), "WAITING FOR PHONE");
  printCentered(buf, CX, 42, 2, app.connected ? C_GREEN : C_GREY);
  // 电量统一由导航页顶部绘制，其他页不重复显示
}

// 马里奥主页 / 导航页绘制依赖上面的 drawStatusLine / drawBattery / drawPageDots，故在此处包含
#include "GtaNav.h"
#include "MarioHome.h"

static void truncateTo(char *dst, int cap, const char *src, int maxChars) {
  int n = 0;
  while (src[n] && n < cap - 1 && n < maxChars) { dst[n] = src[n]; n++; }
  dst[n] = 0;
}

// ===== MotoNav 同款矢量天气图标（照抄 boards/175/.../WeatherPage.h）=====
// 图标编号：0 晴 1 多云 2 阴 3 雨 4 大雨 5 雷雨 6 雪 7 雾霾 8 雨夹雪 9 沙尘 10 夜晴 11 夜多云
#define WX_SUN   0xFE60
#define WX_CLOUD 0xDEFB
#define WX_DARK  0x8C71
#define WX_RAIN  0x4D7F
#define WX_DUST  0xC4A8

// 粗线：沿线段画一串抗锯齿圆点
static void wxLine(float x0, float y0, float x1, float y1, float w, uint16_t c) {
  float len = sqrtf((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
  int n = max(1, (int)(len / 1.5f));
  for (int i = 0; i <= n; i++) aaDisc(x0 + (x1 - x0) * i / n, y0 + (y1 - y0) * i / n, w / 2, c);
}
static void wxSun(float cx, float cy, float r) {
  for (int k = 0; k < 8; k++) {
    float a = k * PI / 4;
    wxLine(cx + cosf(a) * r * 1.35f, cy + sinf(a) * r * 1.35f, cx + cosf(a) * r * 1.75f, cy + sinf(a) * r * 1.75f, max(2.0f, r * 0.18f), WX_SUN);
  }
  aaDisc(cx, cy, r, WX_SUN);
}
static void wxMoon(float cx, float cy, float r) {
  aaDisc(cx, cy, r, WX_SUN);
  aaDisc(cx + r * 0.45f, cy - r * 0.3f, r * 0.82f, C_BLACK);
}
// 云：三个圆 + 圆角底座
static void wxCloud(float cx, float cy, float s, uint16_t c) {
  aaDisc(cx - s * 0.5f, cy + s * 0.08f, s * 0.42f, c);
  aaDisc(cx + s * 0.05f, cy - s * 0.2f, s * 0.58f, c);
  aaDisc(cx + s * 0.55f, cy + s * 0.12f, s * 0.38f, c);
  int r = (int)(s * 0.25f);
  gfx->fillRoundRect((int)(cx - s * 0.92f), (int)(cy + s * 0.02f), (int)(s * 1.84f), (int)(s * 0.5f), r, c);
}
// 画一个天气图标；s ≈ 图标半宽
static void drawWxIcon(int id, float cx, float cy, float s) {
  switch (id) {
    case 0: wxSun(cx, cy, s * 0.55f); break;
    case 10: wxMoon(cx, cy, s * 0.7f); break;
    case 1: case 11:
      if (id == 1) wxSun(cx + s * 0.3f, cy - s * 0.3f, s * 0.42f); else wxMoon(cx + s * 0.3f, cy - s * 0.35f, s * 0.5f);
      wxCloud(cx - s * 0.12f, cy + s * 0.2f, s * 0.78f, WX_CLOUD);
      break;
    case 2: wxCloud(cx, cy, s * 0.95f, WX_CLOUD); break;
    case 3: case 4: case 8: {
      int drops = id == 4 ? 4 : 3;
      for (int k = 0; k < drops; k++) {
        float x = cx + (k - (drops - 1) / 2.0f) * s * 0.42f;
        if (id == 8 && k % 2) aaDisc(x - s * 0.08f, cy + s * 0.72f, s * 0.11f, C_WHITE);
        else wxLine(x, cy + s * 0.5f, x - s * 0.16f, cy + s * 0.92f, max(2.0f, s * 0.1f), WX_RAIN);
      }
      wxCloud(cx, cy - s * 0.2f, s * 0.9f, id == 4 ? WX_DARK : WX_CLOUD);
      break;
    }
    case 5: {
      wxCloud(cx, cy - s * 0.25f, s * 0.9f, WX_DARK);
      float x = cx, y = cy + s * 0.2f;           // 闪电
      gfx->fillTriangle((int)(x + s * 0.12f), (int)y, (int)(x - s * 0.22f), (int)(y + s * 0.42f), (int)(x + s * 0.02f), (int)(y + s * 0.42f), WX_SUN);
      gfx->fillTriangle((int)(x + s * 0.1f), (int)(y + s * 0.3f), (int)(x - s * 0.12f), (int)(y + s * 0.85f), (int)(x + s * 0.2f), (int)(y + s * 0.3f), WX_SUN);
      break;
    }
    case 6:
      wxCloud(cx, cy - s * 0.2f, s * 0.9f, WX_CLOUD);
      for (int k = 0; k < 3; k++) aaDisc(cx + (k - 1) * s * 0.42f, cy + s * 0.68f + (k % 2) * s * 0.18f, s * 0.11f, C_WHITE);
      break;
    case 7: case 9:
      for (int k = 0; k < 4; k++) {
        float y = cy - s * 0.45f + k * s * 0.3f, off = (k % 2) * s * 0.18f;
        wxLine(cx - s * 0.75f + off, y, cx + s * 0.6f + off, y, max(3.0f, s * 0.16f), id == 9 ? WX_DUST : WX_DARK);
      }
      break;
    default: wxCloud(cx, cy, s * 0.95f, WX_CLOUD);
  }
}
// 温度大字 + 度数小圆圈
static void drawTemp(int t, int cx, int y, int size, uint16_t c) {
  String v = String(t);
  int w = v.length() * 6 * size;
  printCentered(v, cx - size * 2, y, size, c);
  float ox = cx - size * 2 + w / 2.0f + size * 1.6f, oy = y + size * 2.5f;
  for (int a = 0; a < 360; a += 12) aaDisc(ox + cosf(a * PI / 180) * size * 1.3f, oy + sinf(a * PI / 180) * size * 1.3f, max(1.5f, size * 0.32f), c);
}

// 天气图标（旧版，保留兼容其它调用）：0晴 1多云 2阴 3小雨 4中雨 5雷雨 6雪 7雾
// (cx,cy) 为中心，r 为半径
uint8_t weatherFrame = 0;
static void drawWeatherIcon(int id, int cx, int cy, int r, bool dim = false) {
  uint16_t sun = dim ? 0x8400 : C_YELLOW;
  uint16_t cloud = dim ? 0x630C : C_WHITE;
  uint16_t rain = dim ? 0x39C7 : C_CYAN;
  bool hasSun = id <= 1;
  bool hasCloud = id >= 1 && id != 0;
  bool isRain = id >= 3 && id <= 5;
  bool isSnow = id == 6;
  if (hasSun) {
    gfx->fillCircle(cx + (hasCloud ? -r / 3 : 0), cy - (hasCloud ? r / 3 : 0), r / 2, sun);
    for (int i = 0; i < 8; i++) {
      float a = i * PI / 4;
      int sx = cx + (hasCloud ? -r / 3 : 0), sy = cy - (hasCloud ? r / 3 : 0);
      gfx->drawLine(sx + (int)(cosf(a) * (r / 2 + 4)), sy + (int)(sinf(a) * (r / 2 + 4)),
                    sx + (int)(cosf(a) * (r / 2 + 10)), sy + (int)(sinf(a) * (r / 2 + 10)), sun);
    }
  }
  if (hasCloud || id == 7) {
    int bx = cx + (hasSun ? r / 5 : 0), by = cy + (hasSun ? r / 6 : 0);
    gfx->fillCircle(bx - r / 3, by, r / 3, cloud);
    gfx->fillCircle(bx + r / 4, by - r / 6, r * 2 / 5, cloud);
    gfx->fillCircle(bx, by + r / 6, r / 2, cloud);
    gfx->fillRect(bx - r / 2, by, r, r / 3, cloud);
    if (id == 7) {
      for (int k = 0; k < 3; k++)
        gfx->drawLine(bx - r / 2, by + r / 2 + k * 4, bx + r / 2, by + r / 2 + k * 4, cloud);
    }
  }
  if (isRain || isSnow) {
    int n = id == 4 ? 4 : id == 5 ? 5 : 3;
    for (int k = 0; k < n; k++) {
      int x = cx - r / 2 + k * (r / max(n - 1, 1));
      int y = cy + r / 2 + ((weatherFrame * 3 + k * 5) % 12);
      if (isSnow) { aaDisc(x, y, 2, cloud); }
      else {
        for (int t = 0; t < 5; t++) fbPixel(x + t / 3, y + t, rain);
      }
    }
  }
  if (id == 5) {
    gfx->fillTriangle(cx - 2, cy + r / 3, cx + 8, cy + r / 3, cx + 1, cy + r / 2 + 8, sun);
    gfx->fillTriangle(cx + 1, cy + r / 2 + 8, cx + 8, cy + r / 3, cx - 1, cy + r / 2 + 14, sun);
  }
}

// 程序化天气背景（渐变 + 光晕 + 动态雨/雪），不占用图片资源
static void weatherBackground(int icon) {
  uint16_t top, bot;
  if (icon == 0)      { top = 0x1D3F; bot = 0xFC60; }  // 晴：蓝→暖橙
  else if (icon == 1) { top = 0x2D5B; bot = 0x73AE; }  // 多云：灰蓝
  else if (icon == 2) { top = 0x2D4B; bot = 0x5ACB; }  // 阴
  else if (icon == 6) { top = 0x1A7D; bot = 0x4D7F; }  // 雪：冷蓝
  else if (icon == 5) { top = 0x10A3; bot = 0x394B; }  // 雷雨：深紫
  else                { top = 0x0C39; bot = 0x2D6B; }  // 雨：深蓝
  for (int y = 0; y < LCD_HEIGHT; y++) {
    uint16_t c = blend565(bot, top, (uint32_t)(32 * y / LCD_HEIGHT));
    for (int x = 0; x < LCD_WIDTH; x++) fbPixel(x, y, c);
  }
  // 晴天光晕
  if (icon == 0) {
    for (int y = 0; y < LCD_HEIGHT; y++)
      for (int x = 0; x < LCD_WIDTH; x++) {
        float d = sqrtf((float)(x - 360) * (x - 360) + (float)(y - 90) * (y - 90));
        if (d < 150) fbPixel(x, y, blend565(0xFFE0, fb[(int32_t)y * LCD_WIDTH + x], (uint32_t)(32 * (1 - d / 150))));
      }
  }
  // 缓慢飘动的云带
  if (icon == 1 || icon == 2 || icon == 7) {
    int off = (weatherFrame * 2) % 466;
    for (int k = 0; k < 3; k++) {
      int yy = 100 + k * 120;
      for (int x = 0; x < 466; x++) {
        float v = sinf((x + off + k * 90) / 60.0f) * 8;
        for (int t = 0; t < 6; t++) fbPixel(x, yy + (int)v + t, 0x6B4D);
      }
    }
  }
  // 动态雨滴 / 雪花（按帧下落）
  if (icon >= 3 && icon <= 5 || icon == 6) {
    for (int k = 0; k < 46; k++) {
      int x = (k * 97 + 31) % 466;
      int y = (k * 53 + weatherFrame * (icon == 6 ? 4 : 11)) % 466;
      if (icon == 6) aaDisc(x, y, 2, 0xBDF7);
      else for (int t = 0; t < 8; t++) fbPixel(x + t / 4, y + t, 0x7BEF);
    }
    if (icon == 5 && (weatherFrame % 9) < 2) {
      for (int t = 0; t < 60; t++) fbPixel(330 + t / 2, 90 + t, 0xFFE0);
    }
  }
}

// ---------- 第一页：音乐控制器 ----------
// 圆形专辑封面（程序化生成，后续可由 App 推送真实封面位图）
void drawCover(int cx, int cy, int r) {
  for (int y = -r; y <= r; y++) {
    for (int x = -r; x <= r; x++) {
      if (x * x + y * y > r * r) continue;
      float u = (x + r) / (2.0f * r), v = (y + r) / (2.0f * r);
      uint32_t rr = (uint32_t)(22 + 120 * u + 40 * sinf(v * 9.0f));
      uint32_t gg = (uint32_t)(18 + 60 * v + 30 * cosf(u * 7.0f));
      uint32_t bb = (uint32_t)(40 + 110 * (1.0f - u) + 25 * sinf((u + v) * 12.0f));
      uint16_t c = (uint16_t)(((rr >> 3) << 11) | ((gg >> 2) << 5) | (bb >> 3));
      fbPixel(cx + x, cy + y, c);
    }
  }
  // 封面上的圆环与中心点，模拟唱片
  for (int a = 0; a < 360; a += 2) {
    float ang = a * PI / 180.0f;
    for (int k = 0; k < 3; k++) {
      int rr = r - 10 - k * 8;
      fbPixel(cx + (int)(cosf(ang) * rr), cy + (int)(sinf(ang) * rr), 0x7BCF);
    }
  }
  aaDisc(cx, cy, 12, C_WHITE);
  aaDisc(cx, cy, 4, 0x1082);
}

void drawMusicPage() {
  fbClear(C_BLACK);
  drawCover(140, 215, 88);

  // 右侧：歌名 / 歌手 / 两行歌词
  char t[40], a[40], l1[48], l2[48];
  truncateTo(t, sizeof(t), music.title[0] ? music.title : "No Track", 12);
  truncateTo(a, sizeof(a), music.artist[0] ? music.artist : "--", 16);
  truncateTo(l1, sizeof(l1), music.lyric[0], 14);
  truncateTo(l2, sizeof(l2), music.lyric[1], 14);
  printLeft(t, 250, 140, 3, C_WHITE);
  printLeft(a, 250, 178, 2, C_GREY);
  printLeft(l1, 250, 208, 2, 0xC618);
  printLeft(l2, 250, 236, 2, C_WHITE);

  // 播放进度：红=已播，蓝=总长
  int px = 250, pw = 170, py = 278;
  gfx->fillRect(px, py, pw, 3, 0x2D6F);
  int done = music.total > 0 ? constrain(music.elapsed * pw / music.total, 0, pw) : 0;
  gfx->fillRect(px, py, done, 3, C_RED);
  aaDisc(px + done, py + 1, 4, C_RED);
  char tm[40];
  snprintf(tm, sizeof(tm), "%d:%02d", music.elapsed / 60, music.elapsed % 60);
  printLeft(tm, px, py + 8, 1, C_RED);
  snprintf(tm, sizeof(tm), "%d:%02d", music.total / 60, music.total % 60);
  printLeft(tm, px + pw - 24, py + 8, 1, C_GREY);

  // 三个控制按钮
  const int bx[3] = {280, 340, 400};
  for (int i = 0; i < 3; i++) {
    int x = bx[i], y = 328;
    uint16_t c = app.connected && music.have ? C_WHITE : C_DIM;
    if (music.pressed == i) aaDisc(x, y, 20, 0x19A7);
    if (i == 1) {
      if (music.playing) {
        gfx->fillRect(x - 9, y - 12, 6, 24, c);
        gfx->fillRect(x + 3, y - 12, 6, 24, c);
      } else gfx->fillTriangle(x - 8, y - 13, x - 8, y + 13, x + 13, y, c);
    } else {
      int sign = i == 0 ? -1 : 1;
      gfx->fillTriangle(x - sign * 9, y - 11, x - sign * 9, y + 11, x + sign * 8, y, c);
      gfx->fillRect(x + sign * 11 - 2, y - 11, 4, 22, c);
    }
  }

  // 音量条：- [====o----] +
  int vx = 230, vw = 150, vy = 386;
  printLeft("-", vx - 16, vy - 5, 2, C_GREY);
  gfx->fillRect(vx, vy, vw, 3, 0x2D6F);
  int vd = constrain(music.volume * vw / 100, 0, vw);
  gfx->fillRect(vx, vy, vd, 3, C_RED);
  aaDisc(vx + vd, vy + 1, 5, C_WHITE);
  printLeft("+", vx + vw + 8, vy - 5, 2, C_GREY);
  snprintf(tm, sizeof(tm), "VOL %d", music.volume);
  printCentered(tm, CX, 406, 1, C_GREY);
  drawPageDots();
}

// ---------- 第二页：主页 / 导航 ----------
void drawTurnArrow(int cx, int cy, int turn, uint16_t col) {
  // 粗箭头：0 直行 / 1 左 / 2 右 / 3 掉头 / 4 到达
  if (turn == 4) { aaDisc(cx, cy, 20, C_GREEN); return; }
  float a = turn == 1 ? -PI / 2 : turn == 2 ? PI / 2 : turn == 3 ? PI : 0;
  float dx = sinf(a), dy = -cosf(a);
  int ex = cx + (int)(dx * 34), ey = cy + (int)(dy * 34);
  for (int w = -4; w <= 4; w++)
    gfx->drawLine(cx - (int)(dy * w), cy + (int)(dx * w), ex - (int)(dy * w), ey + (int)(dx * w), col);
  gfx->fillTriangle(ex + (int)(dx * 16), ey + (int)(dy * 16),
                    ex + (int)(-dy * 16), ey + (int)(dx * 16),
                    ex - (int)(dy * 16), ey - (int)(dx * 16), col);
}

// 老固件同款大转向图标（居中 ICON_CY=188）
void drawBigTurn(int turn, uint16_t col) {
  const int cx = CX, cy = 188;
  float a = turn == 1 ? -PI / 2 : turn == 2 ? PI / 2 : turn == 3 ? PI : 0;
  float dx = sinf(a), dy = -cosf(a);
  int sx = cx - (int)(dx * 30), sy = cy - (int)(dy * 30);
  int ex = cx + (int)(dx * 44), ey = cy + (int)(dy * 44);
  for (int w = -9; w <= 9; w++)
    gfx->drawLine(sx - (int)(dy * w), sy + (int)(dx * w),
                  ex - (int)(dy * w), ey + (int)(dx * w), col);
  gfx->fillTriangle(ex + (int)(dx * 30), ey + (int)(dy * 30),
                    ex + (int)(-dy * 26), ey + (int)(dx * 26),
                    ex - (int)(dy * 26), ey - (int)(dx * 26), col);
}

// 外圈进度环（老固件同款，r=228~233）
void drawRingProgress(float p, uint16_t col) {
  for (int a = -90; a < -90 + (int)(360 * constrain(p, 0.0f, 1.0f)); a++) {
    float r = a * PI / 180.0f;
    for (int w = 0; w < 6; w++)
      fbPixel(CX + (int)(cosf(r) * (228 + w)), CX + (int)(sinf(r) * (228 + w)), col);
  }
}

  // ---- 地图式箭头路线轨迹（不是简版箭头）----
  // 有 #RT 真实路线点就用真实折线；没有则按转向类型程序化生成一条示意轨迹。
static void routePath(int pts[][2]) {
  if (nav.routeN >= 2) {
    for (int i = 0; i < nav.routeN; i++) { pts[i][0] = nav.routePts[i][0]; pts[i][1] = nav.routePts[i][1]; }
    return;
  }
  const int t = nav.turn;
  int tx = t == 1 ? 150 : t == 2 ? 316 : 233;
  int p[6][2] = {{233, 330}, {233, 282}, {233, 226},
                 {tx, 226}, {tx, t == 3 ? 290 : 170},
                 {t == 3 ? 316 : tx, t == 3 ? 300 : 130}};
  for (int i = 0; i < 6; i++) { pts[i][0] = p[i][0]; pts[i][1] = p[i][1]; }
}

static void drawRouteTrack(int &pointCount) {
  int pts[10][2] = {{0}};
  routePath(pts);
  pointCount = nav.routeN >= 2 ? nav.routeN : 6;
  // 地图底纹：淡街道网格，避免纯黑
  for (int g = 46; g < 466; g += 58) {
    for (int y = 40; y < 430; y += 3) fbPixel(g, y, 0x0C31);
    for (int x = 40; x < 430; x += 3) fbPixel(x, g, 0x0C31);
  }
  // 粗折线：深色描边 + 荧光绿主线（逐点画圆，圆头拐角）
  for (int pass = 0; pass < 2; pass++) {
    uint16_t c = pass == 0 ? 0x1B3A : C_LIME;
    int r = pass == 0 ? 9 : 6;
    for (int s = 0; s < pointCount - 1; s++) {
      int x0 = pts[s][0], y0 = pts[s][1], x1 = pts[s + 1][0], y1 = pts[s + 1][1];
      int len = (int)sqrtf((float)(x1 - x0) * (x1 - x0) + (float)(y1 - y0) * (y1 - y0));
      for (int k = 0; k <= len; k += 2) {
        int x = x0 + (x1 - x0) * k / max(len, 1);
        int y = y0 + (y1 - y0) * k / max(len, 1);
        aaDisc(x, y, r, c);
      }
    }
  }
  // 沿路行进方向小箭头
  for (int s = 0; s < pointCount - 1; s++) {
    int x0 = pts[s][0], y0 = pts[s][1], x1 = pts[s + 1][0], y1 = pts[s + 1][1];
    float dx = x1 - x0, dy = y1 - y0;
    float L = sqrtf(dx * dx + dy * dy);
    if (L < 40) continue;
    dx /= L; dy /= L;
    for (float d = 40; d < L - 30; d += 70) {
      int x = x0 + (int)(dx * d), y = y0 + (int)(dy * d);
      gfx->fillTriangle(x + (int)(dx * 9), y + (int)(dy * 9),
                        x - (int)(dy * 6) - (int)(dx * 5), y + (int)(dx * 6) - (int)(dy * 5),
                        x + (int)(dy * 6) - (int)(dx * 5), y - (int)(dx * 6) - (int)(dy * 5), C_BLACK);
    }
  }
  // 当前位置：白心 + 荧光绿圈
  aaDisc(pts[0][0], pts[0][1], 12, C_LIME);
  aaDisc(pts[0][0], pts[0][1], 6, C_WHITE);
  // 终点旗
  int ex = pts[pointCount - 1][0], ey = pts[pointCount - 1][1];
  gfx->fillRect(ex - 1, ey - 26, 2, 26, C_WHITE);
  gfx->fillTriangle(ex + 1, ey - 26, ex + 1, ey - 10, ex + 20, ey - 18, C_RED);
}

void drawHomePage() {
  fbClear(C_BLACK);
  // 主页与导航共用一页，按导航状态自动切换：
  // 无导航 → 超级马里奥主页（像素时钟）；开始导航/巡航 → 马里奥风格真实城市地图导航
  //
  // 底图 bulk 到齐前先保持主页：App 一按导航就发 #e/S/#z 把 nav.active 置真，
  // 但光栅地图还要几百毫秒~几秒才传完解码。旧逻辑这时进导航页只画「等待画面/CRUISE 大字」，
  // 用户会先看到那个临时画面再闪成地图。现在数据没就绪就继续画主页，
  // 等底图与位姿帧对齐后再一次性切入真正的导航地图，中间不再闪占位画面。
  if (!nav.active || !navMapDataReady()) { drawMarioHome(millis() / 90); return; }

  // 导航页使用从 NAV 移植的完整光栅地图/路线/HUD（Peek 的音乐/天气/胎压页不受影响）。
  // onWaitScreen 由 NAV 导航模块维护，主页无导航时仍走超级马里奥时钟。
  navMapFrame();

}

// ---------- 第三页：天气（仅一页：当前天气 + 逐小时预报）----------
static void drawWeatherMain() {
  if (weather.city[0]) cjkText(weather.city, CX, 52, 2, C_WHITE);
  else if (weather.desc[0]) cjkText(weather.desc, CX, 52, 2, C_WHITE);
  drawWxIcon(weather.icon, CX - 78, 165, 58);
  drawTemp(weather.temp, CX + 82, 135, 8, C_WHITE);
  char buf[48];
  if (weather.desc[0] && strcmp(weather.city, weather.desc)) cjkText(weather.desc, CX, 232, 1, C_CYAN);
  snprintf(buf, sizeof(buf), "H %d  L %d  RH %d%%", weather.high, weather.low, weather.humidity);
  printCentered(buf, CX, 252, 2, C_GREY);

  // 圆弧屏幕左右会被表圈裁切，逐小时最多显示 5 列并整体居中。
  int n = min(weather.forecastN, weather.hourly ? 5 : 4);
  if (weather.hourly) {
    for (int i = 0; i < n; i++) {
      int x = CX + (int)((i - (n - 1) / 2.0f) * 80);
      char hh[8]; snprintf(hh, sizeof(hh), "%02d:00", weather.forecastHour[i]);
      printCentered(hh, x, 288, 2, C_GREY);
      drawWxIcon(weather.forecastIcon[i], x, 328, 19);
      String t = String(weather.forecast[i]);
      printCentered(t, x - 4, 356, 2, C_WHITE);
      float ox = x - 4 + t.length() * 6 + 3, oy = 359;
      for (int a = 0; a < 360; a += 30) aaDisc(ox + cosf(a * PI / 180) * 2.6f, oy + sinf(a * PI / 180) * 2.6f, 0.9f, C_WHITE);
      if (weather.forecastProb[i] >= 10) printCentered(String(weather.forecastProb[i]) + "%", x, 380, 2, WX_RAIN);
    }
  } else {
    static const char *WK[] = {"", "MON", "TUE", "WED", "THU", "FRI", "SAT", "SUN"};
    for (int i = 0; i < n; i++) {
      int x = CX + (int)((i - (n - 1) / 2.0f) * 92);
      const char *lb = i == 0 ? "TODAY" : WK[weather.forecastHour[i] >= 1 && weather.forecastHour[i] <= 7 ? weather.forecastHour[i] : 0];
      printCentered(lb, x, 288, 2, i == 0 ? C_CYAN : C_GREY);
      drawWxIcon(weather.forecastIcon[i], x, 330, 20);
      printCentered(String(weather.forecast[i]) + "/" + String(weather.forecastLow[i]), x, 362, 2, C_WHITE);
    }
  }
  if (!n) printCentered("FORECAST UNAVAILABLE", CX, 322, 2, C_GREY);
  if (weather.time[0]) printCentered(String("QWEATHER ") + weather.time, CX, 406, 1, 0x5AEB);
}

void drawWeatherPage() {
  fbClear(C_BLACK);
  if (!weather.valid) {
    drawWxIcon(1, CX, 190, 60);
    printCentered("WEATHER", CX, 70, 2, C_GREY);
    printCentered(app.connected ? "LOADING..." : "NO PHONE", CX, 290, 3, C_GREY);
    drawPageDots();
    return;
  }
  drawWeatherMain();
  drawPageDots();
}

// 蓝牙配对码覆盖层：iPhone 系统 HID 配对时在此输入圆屏显示的 6 位码
void drawPairOverlay() {
  if (!pairReq) return;
  if (pairLocked) {
    gfx->fillRoundRect(48, 170, 370, 126, 16, C_BLACK);
    gfx->drawRoundRect(48, 170, 370, 126, 16, C_RED);
    printCentered("PAIRING LOCKED", CX, 205, 2, C_RED);
    printCentered("Reboot to pair", CX, 245, 2, C_GREY);
    return;
  }
  if (pairDone) {
    gfx->fillRoundRect(48, 170, 370, 126, 16, C_BLACK);
    gfx->drawRoundRect(48, 170, 370, 126, 16, pairOk ? C_GREEN : C_RED);
    printCentered(pairOk ? "PAIRED OK" : "PAIR FAILED", CX, 205, 2, pairOk ? C_GREEN : C_RED);
    printCentered(pairOk ? "Media sync ready" : "Try again", CX, 245, 2, C_GREY);
    return;
  }
  char code[8];
  snprintf(code, sizeof(code), "%06lu", (unsigned long)pairCode);
  gfx->fillRoundRect(48, 150, 370, 166, 16, C_BLACK);
  gfx->drawRoundRect(48, 150, 370, 166, 16, C_YELLOW);
  printCentered("BLUETOOTH PAIR CODE", CX, 172, 2, C_YELLOW);
  printCentered(code, CX, 236, 6, C_WHITE);
  printCentered("Enter on iPhone", CX, 292, 2, C_GREY);
}

// 把指定页离屏渲染到 dst（只画不刷屏）。绘制函数同时写全局 fb 与 gfx 内部画布，
// 两者都必须临时改指向；app.page 也临时切到目标页，保证页码点/状态一致。
// 这样拖动一开始就把"目标页"准备好：露出区显示真实下一页而不是黑边。
static void renderPageOffscreen(int page, uint16_t *dst) {
  if (!dst || !fb) return;
  uint16_t *fbSave = fb;
  int pageSave = app.page;
  fb = dst;
  gfx->attach(dst);
  app.page = page;
  switch (page) {
    case PAGE_MUSIC:   drawMusicPageNew(); break;
    case PAGE_WEATHER: drawWeatherPage();  break;
    case PAGE_TPMS:    drawTpmsPage();     break;
    default:           drawHomePage();      break;
  }
  app.page = pageSave;
  gfx->attach(fbSave);
  fb = fbSave;
}

void renderCurrentPage() {
  // 跟手拖动 / 松手收尾动画：直接拼接快照，不重画页面（快且跟手）
  if (dragActive || animActive) {
    if (animActive) {
      int p = (int)(millis() - animStart);
      if (p >= (int)ANIM_MS) {
        animActive = false;
        dragActive = false;
      } else {
        // ease-out：起步快、收尾缓，手感更顺
        float t = (float)p / ANIM_MS;
        float e = 1.0f - (1.0f - t) * (1.0f - t);
        dragPos = animFrom + (int)((animTo - animFrom) * e);
      }
    }
    if (dragActive || animActive) {
      renderSlide(dragPos, snapA, snapB);
      flushFrame();
      return;
    }
    // 动画刚结束：落到新页，继续正常绘制
  }

  switch (app.page) {
    case PAGE_MUSIC: drawMusicPageNew(); break;
    case PAGE_WEATHER: drawWeatherPage(); break;
    case PAGE_TPMS: drawTpmsPage(); break;
    default: drawHomePage(); break;
  }
  drawPairOverlay();
  flushFrame();
  music.dirty = weather.dirty = nav.dirty = app.dirty = tpms.dirty = false;
  if (pairReq && pairDone) pairReq = false;   // 显示一次配对结果后清除
}

// ---------- 触摸 ----------
// 音乐页命中：左切歌(0) / 封面暂停(1) / 右切歌(2)，返回 -1 表示非按键。
// 左右键圆心与 CoverArt.h drawMusicKeys 严格一致：CX±181，y=CX，半径放宽到 42。
// 暂停命中区=中心专辑封面(半径 132)，点封面任意处即播放/暂停。
int musicButtonAt(int x, int y) {
  const int cxL = CX - 181, cxR = CX + 181, cy = CX;
  if (abs(y - cy) <= 42) {
    if (abs(x - cxL) <= 42) return 0;   // 上一首
    if (abs(x - cxR) <= 42) return 2;   // 下一首
  }
  int dx = x - CX, dy = y - CX;
  if (dx * dx + dy * dy <= 132 * 132) return 1;   // 点专辑封面 = 播放/暂停
  return -1;
}

// 音量已改由实体键（BOOT 减 / PWR 加）控制，取消了屏幕触摸 +/- 按钮。

void touchPoll() {
  static uint32_t lastPoll = 0;
  uint32_t now = millis();
  if (!touchOK || (!touchIrq && !touchDown)) return;
  if (now - lastPoll < 8) return;
  lastPoll = now;
  touchIrq = false;
  int16_t rx[5] = {0}, ry[5] = {0};
  uint8_t n = touch.getPoint(rx, ry, 1);
  if (n > 0) {
    // 触摸芯片坐标与画面相反
    int x = LCD_WIDTH - 1 - rx[0], y = LCD_HEIGHT - 1 - ry[0];
    if (!touchDown) {
      touchDown = true;
      touchX0 = touchX1 = x; touchY0 = touchY1 = y;
      swipeActive = false; dragActive = false; animActive = false; snapBValid = false;
      musicTapArmed = false;
      if (app.page == PAGE_MUSIC) {
        music.pressed = musicButtonAt(x, y);
        // 起点命中任一音乐键：本轮按点按处理，横滑阈值放宽，避免点按微抖被吞。
        musicTapArmed = (music.pressed >= 0);
        music.dirty = true;
      }
      notifyText("T,P," + String(x) + "," + String(y));
    }
    touchX1 = x; touchY1 = y; touchLastSeen = now;
    int dx = x - touchX0, dy = y - touchY0;

    // 报警未静音 / 手动输入面板打开时禁止跟手翻页
    bool locked = (tpms.dangerConfirmed && !tpms.alarmDismissed) || tpmsEditActive();

    // 首次超过启动阈值且水平为主 → 进入跟手拖动：抓旧页快照 + 离屏渲染目标页
    // 起点在音乐键上时阈值提到 30px：手指点按键难免有 10~20px 微抖，
    // 原来 10px 就把点按吞成翻页 = "切歌键点不动"。30px 仍需真横滑才翻页。
    int enterTh = musicTapArmed ? 30 : 10;
    if (!dragActive && !locked && abs(dx) >= enterTh && abs(dx) > abs(dy) * 8 / 10) {
      swipeActive = true;
      uint16_t *a = snapBuffer(&snapA);
      uint16_t *b = snapBuffer(&snapB);
      if (a && b && fb) {
        memcpy(a, fb, (size_t)LCD_WIDTH * LCD_HEIGHT * 2);   // 旧页：手指起点画面
        dragTarget = constrain(app.page + (dx > 0 ? -1 : 1), 0, PAGE_COUNT - 1);
        renderPageOffscreen(dragTarget, b);                  // 新页：离屏画好，露出区可见
        snapBValid = true;
        dragActive = true;
        if (music.pressed >= 0) { music.pressed = -1; music.dirty = true; }
      }
    }
    // 中途反向：目标页变了就重画目标快照（只在换向瞬间，不常见）
    if (dragActive && snapBValid && abs(dx) >= 10) {
      int want = constrain(app.page + (dx > 0 ? -1 : 1), 0, PAGE_COUNT - 1);
      if (want != dragTarget) {
        dragTarget = want;
        renderPageOffscreen(dragTarget, snapB);
      }
    }
    if (dragActive) {
      dragPos = dx;
      app.dirty = true;              // 主循环据此持续重绘 → 画面跟手
    }
  } else if (touchDown && now - touchLastSeen > (dragActive ? 120 : 45)) {
    // 拖拽中用更长超时：跟手期间主循环每帧全屏 SPI 刷屏（天气动态背景/胎压仪表尤其重）
    // 会阻塞 touchPoll 采样，45ms 内没读到点就误判"手指抬起"→位移不足而回弹，
    // 表现为天气↔胎压"划好几次才切得动"。点按仍用 45ms 保证切歌/音量响应。
    touchDown = false;
    int dx = touchX1 - touchX0, dy = touchY1 - touchY0;

    if (dragActive) {
      // 松手：按位移决定切页还是回弹。
      // 关键：新页在拖动开始时已离屏画进 snapB，这里绝不再 renderCurrentPage()/flush，
      // 否则会先刷一帧完整新页、动画又从旧页位置重画，肉眼就是"闪两下"。
      dragActive = false;
      int dir = dx > 0 ? -1 : 1;      // 右滑看上一页，左滑看下一页
      int np = snapBValid ? dragTarget : constrain(app.page + dir, 0, PAGE_COUNT - 1);
      if (np != app.page && abs(dx) >= DRAG_COMMIT) {
        app.page = np;                // 只切逻辑页；画面仍沿用当前拖到的位置
        animFrom = dx;
        animTo = -dir * LCD_WIDTH;    // 旧页朝手指方向滑出屏幕
      } else {
        animFrom = dx;
        animTo = 0;                   // 回弹：snapB 保留目标页，滑回旧页
      }
      dragPos = animFrom;
      animStart = now;
      animActive = true;
      app.dirty = true;
    } else if (musicTapArmed || (abs(dx) < 36 && abs(dy) < 36)) {
      // 普通点按（音乐键 / 音量 +/- / 胎压）
      // musicTapArmed：起点命中音乐键且未进入拖动 → 必定触发，不再卡 36px 位移门限，
      // 这是"切歌/暂停点不动"的兜底修复。
      if (app.page == PAGE_MUSIC) {
        int b = musicButtonAt(touchX0, touchY0);
        if (b >= 0 && b <= 2) {
          if (hidMusicMode) hidMediaKey(b);
          else notifyText(b == 0 ? "T,M,P" : b == 1 ? "T,M,T" : "T,M,N");
        }
        // 音量 +/- 已取消触摸控制，改由 BOOT/PWR 实体键（见 MotoPeek.ino）
      } else if (app.page == PAGE_TPMS) {
        tpmsTap(touchX0, touchY0);
      }
    }
    swipeActive = false;
    if (music.pressed >= 0) { music.pressed = -1; music.dirty = true; }
  }
}
