#pragma once
// ============================================================================
// MotoPeek 的 NAV 导航移植桥：
//   Peek 的 Mario 主页 / 音乐 / 天气 / 胎压页代码完全保留；
//   这里只引入 NAV 的光栅地图、路线、HUD、转向环与大箭头页。
//   所有模块扁平放在 NavPort 目录，保证 Arduino 构建时能正确复制。
// ============================================================================
#include <miniz.h>
#include "NavGlobals.h"
#include "TripProgress.h"
#include "DragonRadar.h"
#include "VectorDrawing.h"
#include "ProgressRings.h"
#include "LaneDrawing.h"
#include "TextBitmaps.h"
#include "MapState.h"
#include "VectorMapReceiver.h"
#include "RasterDecoder.h"
#include "RowWorker.h"
#include "RasterRenderer.h"
#include "RouteRenderer.h"
#include "RasterWorkQueue.h"
#include "BulkReceiver.h"
#include "TextBitmapReceiver.h"
#include "MapPrimitives.h"
#include "MapHud.h"
#include "CameraOverlay.h"
#include "NavigationMarkers.h"
#include "RadarEffects.h"
#include "MapFrame.h"
#include "NavigationPage.h"

// ---- 与 Peek 主循环/协议层的桥接 ----
void navMapInit() {
  mapInit();                 // 路线/光栅/图块缓冲
  initViceSampling();        // 罪恶都市底图轮廓采样
  themeIdx = 1;              // App 默认罪恶都市；pushAll 会再下发一次
  for (int i = 0; i < IMG_SLOTS; i++) {
    imgs[i].show = (uint8_t *)ps_malloc(IMG_MAX);
    imgs[i].recv = (uint8_t *)ps_malloc(IMG_MAX);
    imgs[i].showW = imgs[i].showH = 0;
    imgs[i].recvId = -1;
  }
}

void navMapBulk(const uint8_t *d, size_t n) { handleBulk(d, (int)n); }
void navMapBitmap(const uint8_t *d, size_t n) { handleBitmap(d, (int)n); }

void navMapPoll() {
  pollRasterWork();          // 分片解码光栅，完成后回 K,3,id
  updateRingTarget();
  animateRing();
  updateStats();
  if (pendingAck.length()) {
    notifyText(pendingAck);
    pendingAck = "";
  }
}

// 恢复占位画面：导航一激活就进导航页，底图未到齐时由 NavigationPage 显示
// 「CRUISE」等待画面。不再设 gate 把主页压住（v1.5.7 引入，是导航链路互相等待、
// 画面隔几秒才动一下的起点，v1.5.12 回退）。
void navMapFrame() { drawNavFrame(); }

void navMapReset() {
  inNav = false; cruiseOn = false; cleanOn = false;
  navDir = ""; navDist = 0; navAngle = NAN;
  speedKmh = -1; speedAt = 0; hasCam = false; camLimit = camDist = 0; laneN = 0;
  tripOn = false; tripRemainM = tripEta = tripLights = 0; lightDist = -1;
  progReset(); ringActive = false; ringShown = 0; ringDir = "";
  trafN = 0; rerouteAt = 0; fasterAt = 0; fasterMin = 0; gpsWeak = false;   // 清掉路况/提示条，避免残留到下一段行程
  posFrame = -1; routeFrame = -1; ghostFrame = -1;                          // 清帧号，避免跨行程残留导致路线被跳过
  corrX = corrY = 0; corrAt = 0; hdgRate = 0;                              // 清掉位姿平滑残差
  mapCamN = 0; mapCamFrame = -1;                                            // 清掉小地图电子眼
  cancelPendingRaster();
  rasterBackValid = false;
  mapValid = false; rasterValid = false;
  viewInit = false;
}

// #p,frameId,x*10,y*10,hdg,kmh —— 米制坐标系，frameId 与光栅/路线包头一致
void navMapSetPose(int frame, int xdm, int ydm, int hdg, int kmh) {
  uint32_t now = millis();
  // 与 MotoNav 官方 #p 处理一致：转弯角速度 + 0.4 秒平滑修正，
  // 让 1Hz 定位之间的车标连续，而不是每次 #p 直接跳到新坐标。
  float newRate = 0;
  if (frame == posFrame && posAt && now >= posAt) {
    float fdt = (now - posAt) / 1000.0f;
    float dhd = hdg - posHdg;
    while (dhd > 180) dhd -= 360;
    while (dhd < -180) dhd += 360;
    if (fdt > 0.3f && fdt < 2.5f && kmh >= 6 && fabsf(dhd) < 120) {
      newRate = constrain(dhd / fdt, -45.0f, 45.0f);
    }
    float px, py, ph;
    predictPose(now, 0, px, py, ph);
    float ex = px - xdm / 10.0f, ey = py - ydm / 10.0f;
    float rem = corrAt ? fmaxf(0, 1 - (now - corrAt) / 400.0f) : 0;
    ex += corrX * rem; ey += corrY * rem;
    if (ex * ex + ey * ey < 60 * 60) { corrX = ex; corrY = ey; corrAt = now; }
    else { corrX = corrY = 0; corrAt = 0; }
  }
  hdgRate = newRate;
  posFrame = frame;
  // 位姿帧为权威：若已有路线/原路线但帧号与最新位姿不一致（包乱序或跨程残留），
  // 直接纠正，否则 MapFrame.h / NavigationMarkers.h 的 frame 校验会跳过整条路线。
  if (routeN > 1 && routeFrame != frame) routeFrame = frame;
  if (ghostN > 1 && ghostFrame != frame) ghostFrame = frame;
  if (mapValid && mapFrame != frame) mapValid = false;
  // v1.5.18：不再因位姿帧号不一致就清掉 rasterValid。新块是在备用缓冲解码、
  // 成功后才 installDecodedRaster 交换的，front 缓冲始终是完整可画的一块；
  // 这里一清，换块期间 MapFrame 就退化成 fillScreen(C_BLOCK) 纯白底图，
  // 直到新块解码完「闪一下」才恢复。跨行程清理由 navMapReset()/navMapSetTheme() 负责。
  posX = xdm / 10.0f;
  posY = ydm / 10.0f;
  posHdg = hdg;
  posKmh = kmh;
  posAt = now;
  speedKmh = kmh; speedAt = now;
  // 官方 #p 从不在待机时激活地图：只有已经进入导航页（S/#z/#e）才保持 inNav。
  if (nav.active) inNav = true;
  navDirty = true;
}

void navMapSetSpeed(int kmh) {
  speedKmh = constrain(kmh, -1, 300);
  speedAt = millis();
  posKmh = speedKmh < 0 ? 0 : speedKmh;
  navDirty = true;
}

void navMapSetEta(int remainM, int etaHHMM, int lights) {
  tripRemainM = remainM; tripEta = etaHHMM; tripLights = lights;
  tripOn = remainM > 0;
  if (tripOn) {
    long total = progDone + tripRemainM;
    if (progLastRm >= 0 && total > 0) tripProgress.sample((float)progDone / total, millis());
    progLastRm = remainM; progLastAt = millis();
  }
  navDirty = true;
}

void navMapSetDir(const String &dir, int distM, float angle) {
  navDir = dir;
  navDist = distM;
  navAngle = isnan(angle) ? NAN : angle;
  inNav = true;
  ringDir = "";
  navDirty = true;
}

void navMapSetTheme(int t) {
  int nt = constrain(t, 0, 11);
  if (nt != themeIdx) {
    themeIdx = nt;
    cancelPendingRaster();
    rasterValid = false; rasterBackValid = false; mapValid = false;
    bulks[1].done = false; bulks[2].done = false; bulks[3].done = false;
    viewInit = false;
  }
  navDirty = true;
}

void navMapSetLead(int ms) { leadMs = constrain(ms, 0, 800); navDirty = true; }
void navMapSetClean(bool on) { cleanOn = on; navDirty = true; }
void navMapSetMapOn(bool on) { mapOn = on; navDirty = true; }
void navMapSetNight(bool on) { nightOn = on; navDirty = true; }

// ---- v5.0 路况着色 / 提示条 ----
// 渲染端（NavigationMarkers::drawTraffic / drawNavHints、MapFrame、RouteRenderer）
// 早已写好，这里补上"手机命令 → 状态"的桥接，让这些画面真正能被驱动。
void navMapClearTraffic() { trafN = 0; navDirty = true; }
void navMapAddTraffic(int32_t a, int32_t b, uint8_t s) {
  if (trafN >= TRAF_MAX || b <= a) return;
  trafA[trafN] = constrain(a, 0, 1000000);
  trafB[trafN] = constrain(b, 0, 1000000);
  trafS[trafN] = constrain(s, 2, 4);   // 2 缓行 3 拥堵 4 严重拥堵
  trafN++;
  navDirty = true;
}
void navMapSetReroute(bool on) { rerouteAt = on ? millis() : 0; navDirty = true; }
void navMapSetFaster(int minutes) { fasterAt = millis(); fasterMin = constrain(minutes, 0, 255); navDirty = true; }
void navMapSetGpsWeak(bool on) { gpsWeak = on; navDirty = true; }
void navMapSetTrail(int mode) { trailMode = constrain(mode, 1, 2); navDirty = true; }   // 1 变灰 2 擦除
