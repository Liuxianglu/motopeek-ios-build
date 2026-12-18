#pragma once
#include "TripProgress.h"
String distText(int m);                       // VectorDrawing.h 中定义
void drawLanesAt(float cx, float y0, float maxW, float h);  // LaneDrawing.h
void drawCompassBlip(float px, float py, bool outside);     // RadarEffects.h
void cancelPendingRaster();                   // RasterWorkQueue.h
// ============================================================================
// NAV 导航模块移植适配层。
// 只提供从 MotoNav 搬来的导航渲染代码所需的全局状态/常量，
// Peek 的音乐、天气、胎压、主页状态全部留在原文件里，不被覆盖。
// ============================================================================

// NAV 圆屏布局常量（只用于导航页，不改 Peek 页面）
#define STAGE_FAR_M   500
#define STAGE_NEAR_M  100
#define ICON_CY       188
#define ICON_CY_LANE  172
#define ICON_TOP      120
#define LANES_Y       238
#define DIST_Y        270
#define DIST_Y_LANE   278
#define ROAD_Y        334
#define ROAD_Y_LANE   334
#define BOTTOM_Y      372
#define TEXT_R        200
#define IMG_SLOTS     13
#define IMG_MAX       8192

#ifndef C_SEP
#define C_SEP     0x31A6
#endif
#ifndef C_SIGNRED
#define C_SIGNRED 0xE104
#endif
#define SPEED_Y      50
#define RING_R       222
#define ICON_MAX_W   250
#define MCAM_MAX     10

// 导航文字位图（'B' 包，NAV 大箭头页使用）
struct TextImg {
  uint8_t *show = nullptr;
  uint16_t showW = 0; uint8_t showH = 0;
  uint8_t *recv = nullptr;
  int recvId = -1; uint16_t recvW = 0; uint8_t recvH = 0; uint8_t recvParts = 0; uint32_t recvMask = 0;
};
static TextImg imgs[IMG_SLOTS];

// NAV 导航运行状态（Peek 不覆盖）
bool navDirty = false;
bool needFlush = false;
bool inNav = false;
String navDir = "";
int navDist = 0;
float navAngle = NAN;
bool cruiseOn = false;
bool cleanOn = false;
bool hasCam = false;
int speedKmh = -1;
uint32_t speedAt = 0;
int camLimit = 0, camDist = 0;
int laneN = 0;
uint8_t laneBg[8] = {0}, laneFr[8] = {0xF,0xF,0xF,0xF,0xF,0xF,0xF,0xF};
int mapCamN = 0, mapCamFrame = -1;
int32_t mapCamX[MCAM_MAX], mapCamY[MCAM_MAX];
int mapCamSpd[MCAM_MAX], mapCamTyp[MCAM_MAX];
int8_t mapCamPref[MCAM_MAX];
float mapCamPrefA[MCAM_MAX];
int8_t mapCamPrefK[MCAM_MAX];
float mapCamLockH[MCAM_MAX];
bool tripOn = false;
int tripRemainM = 0, tripEta = 0, tripLights = 0;
bool progOn = true;
long progDone = 0;
int progLastRm = -1;
unsigned long progLastAt = 0;
TripProgress tripProgress;
#define progReset() do { progDone = 0; progLastRm = -1; progLastAt = 0; tripProgress.reset(); } while (0)
int lightDist = -1;
bool onWaitScreen = false;
unsigned long lastRxMs = 0;   // 最近一次收到手机消息（导航数据中断判定）
bool staleShown = false;
bool wxDirty = false;
bool musicDirty = false;
bool musicLyrics = false;
uint32_t lyricImageGeneration = 0;
uint16_t lyricImageTitleRevision = 0, lyricImageArtistRevision = 0;
int qspiMHz = 40;
bool fastFlushOn = true;
void *fastDev = nullptr;
int screenDeg = 0;
volatile uint32_t flushMsAcc = 0, flushCnt = 0;
String pendingProf = "";
bool frameIsMap = false;

// NAV 地图页调用三参数电量图标；Peek 页面仍用 Gfx.h 的两参数版本
static inline void drawBattery(int x0, int y0, bool) { drawBattery(x0, y0); }

// NAV 导航页自己的状态栏/车速块。使用 Peek 的 drawBattery，避免覆盖 Peek 页面实现。
void drawStatus() {
  gfx->fillRect(CX - 9, 21, 9 + 14 + 24 + 2 + 5 + 18 + 4, 19, C_BLACK);
  aaDisc(CX, 30, 7, bleConnected ? C_GREEN : C_GREY);
  drawBattery(CX + 14, 24);
  needFlush = true;
}
void drawSpeedBlock(bool over) {
  if (speedKmh < 0) return;
  int sx = hasCam ? 200 : CX;
  printCentered(String(speedKmh), sx, SPEED_Y, 5, over ? C_RED : C_WHITE);
  printCentered("km/h", sx, SPEED_Y + 46, 2, over ? 0xFC10 : C_GREY);
  if (hasCam) {
    const int bx = 298, by = 76;
    aaDisc(bx, by, 28, C_SIGNRED);
    aaDisc(bx, by, 21, C_WHITE);
    String lim = String(camLimit);
    int sz = lim.length() >= 3 ? 2 : 3;
    printCentered(lim, bx, by - 4 * sz, sz, C_BLACK);
    printCentered(distText(camDist), bx, by + 34, 2, over ? 0xFC10 : C_GREY);
  }
}
