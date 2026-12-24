#pragma once
// MotoPeek 协议层：手机 → 圆屏的文本命令
// 自主命令集；同时兼容官方 App 的部分常用命令（#Z / #TIME / #BOOT / P / C）
#include "Config.h"
#include <Preferences.h>
// AppleMediaClient 依赖 Arduino BLE 封装与 NimBLE 底层头，须先包含它们
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <BLEHIDDevice.h>
#include <BLESecurity.h>
#include "HidMediaKeys.h"
#include "AppleMediaClient.h"

// NAV 导航桥接声明：实体在 NavPort.h 中定义，本文件只调用
extern bool navDirty, cruiseOn, inNav, ringActive, tripOn;
extern bool cleanOn, mapOn, hasCam;
extern unsigned long lastRxMs;   // 实体在 NavPort/NavGlobals.h
extern bool staleShown;
extern int camLimit, camDist, laneN;
extern uint8_t laneBg[8], laneFr[8];
extern int mapCamN, mapCamFrame;
extern int32_t mapCamX[10], mapCamY[10];
extern int mapCamSpd[10], mapCamTyp[10];
extern int8_t mapCamPref[10], mapCamPrefK[10];
extern float mapCamPrefA[10], mapCamLockH[10];
extern String navDir;
extern int navDist, laneN;
void navMapReset();
void navMapSetPose(int frame, int xdm, int ydm, int hdg, int kmh);
void navMapSetSpeed(int kmh);
void navMapSetEta(int remainM, int etaHHMM, int lights);
void navMapSetDir(const String &dir, int distM, float angle);
void navMapSetLead(int ms);
void navMapSetTheme(int t);
void navMapSetClean(bool on);
void navMapSetNight(bool on);
void navMapSetMapOn(bool on);
void navMapClearTraffic();
void navMapAddTraffic(int32_t a, int32_t b, uint8_t s);
void navMapSetReroute(bool on);
void navMapSetFaster(int minutes);
void navMapSetGpsWeak(bool on);
void navMapSetTrail(int mode);
void navMapBitmap(const uint8_t *d, size_t n);
void navMapBulk(const uint8_t *d, size_t n);

AppState app;
MusicState music;
WeatherState weather;
NavState nav;
ClockState clk;
TpmsState tpms;

// ---- 蓝牙配对 / 媒体 HID / AMS 全局状态实体 ----
volatile bool bleAuthed = false;
volatile uint16_t bleConnHandle = 0xFFFF;
volatile uint32_t mediaConnectionEpoch = 0;
volatile unsigned long bleConnAt = 0, bleAuthAt = 0;
// 胎压"手机模拟"标志：true 表示当前显示的胎压来自 App 的 #TP 模拟推送（非真实传感器）。
// 用于区分"推送一条正常胎压数据"与"模拟报警后点恢复正常(应回到实况)"。
static bool tpmsPhoneDemo = false;

volatile uint32_t pairCode = 0;
volatile bool pairReq = false, pairLocked = false, pairDone = false, pairOk = false;
bool hidMusicMode = true;    // 默认开启 AMS/HID 零操作音乐同步
bool amsEnabled = true;
volatile bool bleConnected = false;

// HID 媒体键状态实体
volatile bool hidSubscribed = false, hidSuspended = false, hidReportMode = true, hidNotifyAccepted = false;
volatile uint16_t hidSubscriber = 0xFFFF;
volatile uint32_t hidSessionEpoch = 0;
uint32_t hidSeenEpoch = 0;
bool hidReadyShown = false, hidReleaseOnReady = true;
unsigned long hidInitialReleaseAt = 0;
HidMediaKeys::Pulses hidPulses;

// AMS 客户端实体（AppleMediaClient.h 中定义类）
AppleMediaClient appleMedia;

static char cmdBuf[1024];
static size_t cmdLen = 0;

static int splitFields(char *s, char **out, int max, char sep = ',') {
  int n = 0;
  out[n++] = s;
  while (*s && n < max) {
    if (*s == sep) { *s = 0; out[n++] = s + 1; }
    s++;
  }
  return n;
}
static void copyTo(char *dst, int cap, const char *src) {
  if (!src) { dst[0] = 0; return; }
  strncpy(dst, src, cap - 1);
  dst[cap - 1] = 0;
}
// v1.5.18 自动夜间规则与 App 设置一致：早 7 点前、晚 5:30(17:30) 后使用夜间配色。
// clk.time 为 "HH:MM"，必须同时看时与分，不能只 atoi 出小时。
static bool autoNightNow() {
  int hh = atoi(clk.time), mm = 0;
  if (const char *colon = strchr(clk.time, ':')) mm = atoi(colon + 1);
  return clk.synced && (hh < 7 || hh > 17 || (hh == 17 && mm >= 30));
}
static inline int navHex(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return 15;
}

static void handleCommand(const char *line) {
  if (!line || !*line) return;
  app.lastMsg = millis();
  char tmp[768];
  strncpy(tmp, line, sizeof(tmp) - 1);
  tmp[sizeof(tmp) - 1] = 0;
  char *f[48];
  int n = splitFields(tmp, f, 48);   // 48 段：#c 电子眼 10 点(42 段) / #WXR 降水柱(29 字段)

  if (!strcmp(f[0], "P")) return;                                  // 心跳
  if (!strcmp(f[0], "C") || !strcmp(f[0], "#C")) {                // 结束导航
    nav.active = false; nav.routeN = 0;
    navMapReset();
    nav.dirty = true; app.dirty = true; return;                   // 主页自动切回马里奥时钟
  }
  if (!strcmp(f[0], "#TIME") && n >= 2) {                         // 时间同步
    copyTo(clk.time, sizeof(clk.time), f[1]);
    if (n >= 3) copyTo(clk.date, sizeof(clk.date), f[2]);
    clk.synced = true; clk.syncedAt = millis(); app.dirty = true;
    // v1.5.18：首次拿到时间后，自动夜间模式要按当前时刻重算一次
    // （pushAll 发的 #n,0 早于 #TIME，那时 clk.time 还是 "--:--"）。
    if (navcfg.night == 0) navMapSetNight(autoNightNow());
    return;
  }
  if (!strcmp(f[0], "#Z") && n >= 3) {                            // 音乐状态
    music.have = atoi(f[1]) != 0;
    music.playing = atoi(f[2]) != 0;
    if (n >= 4) music.actions = atoi(f[3]) & 7;
    music.dirty = true; return;
  }
  if (!strcmp(f[0], "#MT") && n >= 2) { copyTo(music.title, sizeof(music.title), f[1]); music.have = true; music.dirty = true; return; }
  if (!strcmp(f[0], "#MA") && n >= 2) { copyTo(music.artist, sizeof(music.artist), f[1]); music.dirty = true; return; }
  if (!strcmp(f[0], "#MP") && n >= 3) { music.elapsed = atoi(f[1]); music.total = atoi(f[2]); music.dirty = true; return; }
  if (!strcmp(f[0], "#ZACK") && n >= 2) { music.ack = constrain(atoi(f[1]), 0, 5); music.ackUntil = millis() + 2500; music.dirty = true; return; }
  if (!strcmp(f[0], "#LY1") && n >= 2) { copyTo(music.lyric[0], sizeof(music.lyric[0]), f[1]); music.dirty = true; return; }
  if (!strcmp(f[0], "#LY2") && n >= 2) { copyTo(music.lyric[1], sizeof(music.lyric[1]), f[1]); music.dirty = true; return; }
  if (!strcmp(f[0], "#VOL") && n >= 2) {
    // 本地音量键刚按下的抑制期内忽略回显，防止 App 异步回读的旧音量把累加值覆盖回去
    // （表现为"只能 +5 -5 就按不动"）。抑制期结束后仍接受 App 的音量同步。
    if (millis() >= music.volLocalUntil) {
      int nv = constrain(atoi(f[1]), 0, 100);
      bool changed = (nv != music.volume);
      music.volume = nv; music.dirty = true;
      if (changed) music.volShowUntil = millis() + 2200;  // 手机音量变化也弹半弧
    }
    return;
  }
  if (!strcmp(f[0], "#HM") && n >= 2) {                          // 媒体控制模式：1=HID/AMS 零操作，0=App 转发
    hidMusicMode = atoi(f[1]) != 0;
    Preferences pr;
    if (pr.begin("motopeek", false)) { pr.putBool("hidmusic", hidMusicMode); pr.end(); }
    music.dirty = true; app.dirty = true;
    extern void amsResend();
    if (hidMusicMode) amsResend();
    notifyText("HM," + String(hidMusicMode ? 1 : 0));
    return;
  }
  if (!strcmp(f[0], "#AMS?")) {                                   // 请求 AMS 当前快照
    extern void amsPushSnapshot();
    amsPushSnapshot();
    return;
  }
  if (!strcmp(f[0], "#ML") && n >= 2) {                           // 歌词开关（由 App 自己处理，回执确认）
    notifyText("ML," + String(atoi(f[1]) ? 1 : 0));
    return;
  }
  if (!strcmp(f[0], "#WXRESET")) {                                // App 天气无数据：清掉 Peek 天气页
    weather.valid = false; weather.forecastN = 0; weather.dirty = true; app.dirty = true; return;
  }
  if (!strcmp(f[0], "#TPR")) {                                    // 恢复正常：退出手机模拟，回到实况（真实传感器值/未连接+0）
    tpmsPhoneDemo = false;
    tpmsRestoreReality();
    notifyText("TPR,OK");
    return;
  }
  if (!strcmp(f[0], "#TP") && n >= 5) {
    // #TP,前轮bar*100,前轮状态,后轮bar*100,后轮状态[,前轮温度,后轮温度]
    int fa = (uint8_t)constrain(atoi(f[2]), 0, 3);
    int ra = (uint8_t)constrain(atoi(f[4]), 0, 3);
    // 关键：模拟报警后点"恢复正常"时，App 发的是一条全正常(状态0/0)的 #TP。
    // 若此前正处于手机模拟报警(危险态)，这条"全正常"应视为"退出模拟、恢复实况"，
    // 而不是把它当成新数据写进去（否则就会残留 2.40/2.35 且显示"传感器已连接"）。
    if (tpmsPhoneDemo && fa == 0 && ra == 0) {
      tpmsPhoneDemo = false;
      tpmsRestoreReality();
      notifyText("TPR,OK");
      return;
    }
    tpms.front = atoi(f[1]) / 100.0f;
    tpms.frontAlarm = (uint8_t)fa;
    tpms.rear = atoi(f[3]) / 100.0f;
    tpms.rearAlarm = (uint8_t)ra;
    if (n >= 7) { tpms.frontTemp = atoi(f[5]); tpms.rearTemp = atoi(f[6]); }
    tpms.sensorMode = false;    // 手机数据源优先
    tpms.phoneMode = true;      // 手机数据源不参与 12 秒离线判定
    tpms.manualMode = false;    // 手机数据覆盖了手动值
    tpmsEditClose();            // 有真实数据即自动退出手动输入
    // 只要推送里含危险(2)/偏低(1)状态，就认为这是 App 主动注入的模拟数据。
    // 注意：真实场景下 App 推正常胎压也只有状态0，不置位，不会被误判为模拟。
    if (fa >= 2 || ra >= 2) tpmsPhoneDemo = true;
    tpms.lastSeen = millis();
    tpms.dirty = true;
    return;
  }
  if (!strcmp(f[0], "#WXF") && n >= 3) {
    weather.hourly = atoi(f[1]) == 1;
    weather.forecastN = min(n - 2, 6);
    for (int i = 0; i < weather.forecastN; i++) weather.forecast[i] = atoi(f[2 + i]);
    weather.dirty = true; return;
  }
  if (!strcmp(f[0], "#W") && n >= 6) {
    // 与 MotoNav 同款：#W,图标,温度,更新时间,H/D,个数,{时刻/星期,图标,温度/高温,降雨%/低温}...
    weather.icon = atoi(f[1]);
    weather.temp = atoi(f[2]);
    copyTo(weather.time, sizeof(weather.time), f[3]);
    weather.hourly = !strcmp(f[4], "H");
    int cnt = min(constrain(atoi(f[5]), 0, 6), (n - 6) / 4);
    weather.forecastN = cnt;
    for (int i = 0; i < cnt; i++) {
      int b = 6 + i * 4;
      weather.forecastHour[i] = atoi(f[b]);
      weather.forecastIcon[i] = atoi(f[b + 1]);
      weather.forecast[i] = atoi(f[b + 2]);
      if (weather.hourly) {
        weather.forecastProb[i] = atoi(f[b + 3]);   // 降雨概率%
        weather.forecastLow[i] = weather.forecast[i] - 6;
      } else {
        weather.forecastLow[i] = atoi(f[b + 3]);    // 按天最低温
        weather.forecastProb[i] = -1;
      }
    }
    weather.valid = true; weather.dirty = true; return;
  }
  if (!strcmp(f[0], "#WX") && n >= 5) {                           // 天气
    copyTo(weather.city, sizeof(weather.city), f[1]);
    copyTo(weather.desc, sizeof(weather.desc), f[2]);
    weather.temp = atoi(f[3]);
    weather.high = n > 4 ? atoi(f[4]) : weather.temp;
    weather.low = n > 5 ? atoi(f[5]) : weather.temp;
    weather.humidity = n > 6 ? atoi(f[6]) : 0;
    weather.icon = n > 7 ? atoi(f[7]) : 0;
    if (n > 8) copyTo(weather.time, sizeof(weather.time), f[8]);
    weather.valid = true; weather.dirty = true; return;
  }
  if (!strcmp(f[0], "#WXE") && n >= 3) {
    int i = constrain(atoi(f[1]), 0, 5);
    copyTo(weather.extra[i], sizeof(weather.extra[i]), f[2]);
    weather.dirty = true; return;
  }
  // #WXR,aqi,alerts,level,rainN,r0,r1,... —— 降雨柱 + 空气 + 预警数（MotoNav 第2/3页）
  if (!strcmp(f[0], "#WXR") && n >= 5) {
    weather.aqi = atoi(f[1]);
    weather.alerts = atoi(f[2]);
    weather.alertLevel = atoi(f[3]);
    weather.rainN = min(constrain(atoi(f[4]), 0, 24), n - 5);
    for (int i = 0; i < weather.rainN; i++) weather.rain[i] = atoi(f[5 + i]);
    weather.dirty = true; return;
  }
  if (!strcmp(f[0], "#NV") && n >= 3) {                           // 导航
    copyTo(nav.road, sizeof(nav.road), f[1]);
    copyTo(nav.instruction, sizeof(nav.instruction), f[2]);
    if (n > 3) copyTo(nav.dist, sizeof(nav.dist), f[3]);
    if (n > 4) copyTo(nav.eta, sizeof(nav.eta), f[4]);
    if (n > 5) nav.turn = atoi(f[5]);
    // nav.active 置位后主页自动切换成导航地图（见 drawHomePage），无需换页
    nav.active = true; nav.dirty = true; app.dirty = true; return;
  }
  if (!strcmp(f[0], "#SP") && n >= 2) { nav.speed = atoi(f[1]); nav.dirty = true; return; }
  // NAV 米制位姿：#p,frameId,x*10,y*10,hdg,kmh（frameId 与光栅/路线包头一致）
  if (!strcmp(f[0], "#p") && n >= 6) {
    // #p 只更新车标位姿，绝不激活导航页。页面激活由 S 方向串 / #z 巡航 / #e / #NV 负责。
    // 手机 App 待机时系统定位仍会持续下发 #p，若在此置 nav.active=true，
    // 会把马里奥主页（nav.active=false）误切成导航地图——即"没点导航却自动跳导航页"。
    // v1.5.20：#p 航向取模归一化到 0..359。以前 constrain(-90,0,359)=0，
    // App 用 atan2 算出的朝西/西南负角全被截成「正北」，底图转几下就卡住不转。
    // 取模既兼容 0..359 的正常值，也兼容 atan2 的 -180..180（以及任何越界值）。
    int pHdg = atoi(f[4]) % 360; if (pHdg < 0) pHdg += 360;
    navMapSetPose(atoi(f[1]), atoi(f[2]), atoi(f[3]), pHdg, constrain(atoi(f[5]), -1, 300));
    nav.speed = atoi(f[5]);
    if (nav.active) { nav.dirty = true; app.dirty = true; }
    return;
  }
  // 老版经纬度位姿兼容（#p,lat*1e7,lng*1e7,hdg,kmh）
  if (!strcmp(f[0], "#p") && n >= 5) {
    poseLat = atoi(f[1]); poseLng = atoi(f[2]);
    int oHdg = atoi(f[3]) % 360; if (oHdg < 0) oHdg += 360;   // v1.5.20 同新分支：负角取模，别截成 0
    poseHdg = oHdg;
    nav.speed = constrain(atoi(f[4]), -1, 300);
    poseValid = true; poseAt = millis(); nav.dirty = true;
    return;
  }
  // NAV HUD：#e,剩余米,HHMM,红绿灯数
  if (!strcmp(f[0], "#e") && n >= 3) {
    navMapSetEta(constrain(atoi(f[1]), 0, 1000000), atoi(f[2]), n >= 4 ? constrain(atoi(f[3]), 0, 999) : 0);
    nav.active = true; nav.dirty = true; app.dirty = true; return;
  }
  // NAV 巡航：#z,1/0。开启时隐藏路线与终点，只留地图/车速/电子眼。
  if (!strcmp(f[0], "#z") && n >= 2) {
    bool on = atoi(f[1]) != 0;
    cruiseOn = on;
    if (on) { inNav = true; navDir = "S"; navDist = 0; ringActive = false; tripOn = false; laneN = 0; nav.active = true; }
    navDirty = true; app.dirty = true; return;
  }
  // NAV 方向串：L,120 / R,80 / S,0 / A,0（橙环 + 大箭头）
  {
    const char *d = f[0];
    bool isDir = !strcmp(d, "L") || !strcmp(d, "R") || !strcmp(d, "S") || !strcmp(d, "A") ||
                 !strcmp(d, "SL") || !strcmp(d, "SR") || !strcmp(d, "LL") || !strcmp(d, "RR");
    if (isDir && n >= 2) {
      float ang = (n >= 3 && f[2][0]) ? atof(f[2]) : NAN;
      navMapSetDir(d, constrain(atoi(f[1]), 0, 100000), ang);
      nav.active = true; nav.dirty = true; app.dirty = true; return;
    }
  }
  // ---- 圆屏设置（NAV 主题编号 + Peek 持久化）----
  if (!strncmp(f[0], "#L", 2) && f[0][2] && n == 1) {       // #L300（无逗号）
    navcfg.lead = constrain(atoi(f[0] + 2), 0, 600); navMapSetLead(navcfg.lead); navcfgSave(); nav.dirty = true; return;
  }
  if (!strcmp(f[0], "#L") && n >= 2) {                       // #L,300
    navcfg.lead = constrain(atoi(f[1]), 0, 600); navMapSetLead(navcfg.lead); navcfgSave(); nav.dirty = true; return;
  }
  if (!strcmp(f[0], "#t") && n >= 2) {                       // NAV 主题 0~11（第三字段=换图请求）
    int t = constrain(atoi(f[1]), 0, 11);
    navMapSetTheme(t);
    navcfg.style = (t == 1 || t == 0 || t == 5 || t == 11) ? (t == 1 ? 0 : t == 0 ? 1 : t == 5 ? 2 : 3) : 0;
    navcfgSave(); nav.dirty = true; app.dirty = true; return;
  }
  if (!strcmp(f[0], "#TURN") && n >= 2) {                    // 转向提示
    navcfg.turnHint = atoi(f[1]) != 0; navcfgSave(); nav.dirty = true; return;
  }
  if (!strcmp(f[0], "#HUD") && n >= 2) {                     // HUD 模式
    navcfg.hud = atoi(f[1]) != 0; navcfgSave(); nav.dirty = true; return;
  }
  if (!strcmp(f[0], "#VIEW") && n >= 2) {                    // 调整视角高低
    navcfg.viewZoom = atoi(f[1]) != 0; navcfgSave(); nav.dirty = true; return;
  }
  if (!strcmp(f[0], "#w") && n >= 2) {                       // 清爽模式
    navcfg.clean = atoi(f[1]) != 0; navMapSetClean(navcfg.clean); navcfgSave(); nav.dirty = true; return;
  }
  if (!strcmp(f[0], "#n") && n >= 2) {                       // 夜间配色 0自动 1白天 2夜间
    navcfg.night = constrain(atoi(f[1]), 0, 2);
    bool night = navcfg.night == 2 || (navcfg.night == 0 && autoNightNow());
    navMapSetNight(night); navcfgSave(); nav.dirty = true; return;
  }
  // NAV HUD 模式：#m,0/1 —— 0 关掉地图回大箭头页，1 开地图
  if (!strcmp(f[0], "#m") && n >= 2) {
    mapOn = atoi(f[1]) != 0; navMapSetMapOn(mapOn); nav.dirty = true; app.dirty = true; return;
  }
  if (!strcmp(f[0], "#RT")) {
    // v1.4.20：#RT,前方米,右侧米,... 相对车的米制坐标（带符号，最多 10 点）。
    // 固件按「当前底图 mpp」投影成像素，路线与底图永远同一比例，跟着路网走。
    // 注意：清空分支必须在 n>=3 守卫之外，否则 "#RT," 永远匹配不到
    if (n < 2 || (n == 2 && !f[1][0])) { nav.routeN = 0; nav.dirty = true; return; }
    int cnt = min((n - 1) / 2, 10);
    for (int i = 0; i < cnt; i++) {
      nav.routePts[i][0] = constrain(atoi(f[1 + i * 2]), -5000, 5000);
      nav.routePts[i][1] = constrain(atoi(f[2 + i * 2]), -5000, 5000);
    }
    nav.routeN = cnt; nav.dirty = true; return;
  }
  if (!strcmp(f[0], "#SL") && n >= 2) { nav.limit = atoi(f[1]); nav.dirty = true; return; }
  // ---- 官方导航叠加层：测速牌 / 车道 / 小地图电子眼（与 MotoNav 协议一致）----
  if (!strcmp(f[0], "#k")) {                              // #k,限速,距离；只有 #k 表示撤销测速牌
    if (n >= 3) { hasCam = true; camLimit = constrain(atoi(f[1]), 0, 300); camDist = constrain(atoi(f[2]), 0, 100000); }
    else hasCam = false;
    navDirty = true; return;
  }
  if (!strcmp(f[0], "#j")) {                              // #j,十六进制车道；只有 #j 表示清车道
    laneN = 0;
    if (n >= 2 && f[1][0]) {
      int len = strlen(f[1]) / 2, m = min(len, 8);
      for (int i = 0; i < m; i++) {
        laneBg[i] = navHex(f[1][2 * i]);
        laneFr[i] = navHex(f[1][2 * i + 1]);
      }
      laneN = m;
    }
    navDirty = true; return;
  }
  if (!strcmp(f[0], "#c")) {                              // #c,frame,x,y,限速,图标,...；只有 #c 清空
    int oldN = min(mapCamN, 10);
    int32_t oldX[10], oldY[10]; int oldT[10];
    int8_t oldP[10], oldK[10]; float oldH[10], oldA[10];
    for (int i = 0; i < oldN; i++) {
      oldX[i] = mapCamX[i]; oldY[i] = mapCamY[i]; oldT[i] = mapCamTyp[i];
      oldP[i] = mapCamPref[i]; oldK[i] = mapCamPrefK[i];
      oldH[i] = mapCamLockH[i]; oldA[i] = mapCamPrefA[i];
    }
    mapCamN = 0;
    if (n >= 6) {
      mapCamFrame = atoi(f[1]);
      for (int i = 2; i + 3 < n && mapCamN < 10; i += 4) {
        int32_t x = atoi(f[i]), y = atoi(f[i + 1]);
        int spd = atoi(f[i + 2]), typ = atoi(f[i + 3]);
        int8_t pref = -1, prefK = 0; float lockH = 0, prefA = 0;
        for (int k = 0; k < oldN; k++) {
          if (oldX[k] == x && oldY[k] == y && oldT[k] == typ) {
            pref = oldP[k]; prefK = oldK[k]; lockH = oldH[k]; prefA = oldA[k]; break;
          }
        }
        mapCamX[mapCamN] = x; mapCamY[mapCamN] = y;
        mapCamSpd[mapCamN] = spd; mapCamTyp[mapCamN] = typ;
        mapCamPref[mapCamN] = pref; mapCamPrefK[mapCamN] = prefK;
        mapCamLockH[mapCamN] = lockH; mapCamPrefA[mapCamN] = prefA;
        mapCamN++;
      }
    }
    navDirty = true; return;
  }
  if (!strcmp(f[0], "#v")  && n >= 2) { int v = constrain(atoi(f[1]), -1, 300); navMapSetSpeed(v); nav.speed = v; nav.dirty = true; return; }
  if (!strcmp(f[0], "#NC") && n >= 2) { nav.camDist = atoi(f[1]); nav.dirty = true; return; }
  // ---- v5.0 路况着色 ----
  // "#u,起米,止米,状态[,起米,止米,状态...]"；状态 2 缓行 3 拥堵 4 严重拥堵。
  // 空包（只有 "#u" 或 "#u,"）表示清空，应对偏航/换路线后路况失效。
  if (!strcmp(f[0], "#u")) {
    navMapClearTraffic();
    for (int i = 1; i + 2 < n; i += 3) {
      navMapAddTraffic(atoi(f[i]), atoi(f[i + 1]), (uint8_t)atoi(f[i + 2]));
    }
    nav.dirty = true; app.dirty = true; return;
  }
  // 重新规划中："#y,1/0"（0 可提前收起提示条）
  if (!strcmp(f[0], "#y") && n >= 2) {
    navMapSetReroute(atoi(f[1]) != 0); nav.dirty = true; app.dirty = true; return;
  }
  // 更快路线："#h,省几分钟" 或 "#h"（不带分钟数）
  if (!strcmp(f[0], "#h")) {
    navMapSetFaster(n >= 2 ? atoi(f[1]) : 0); nav.dirty = true; app.dirty = true; return;
  }
  // GPS 信号弱："#x,1/0"
  if (!strcmp(f[0], "#x") && n >= 2) {
    navMapSetGpsWeak(atoi(f[1]) != 0); nav.dirty = true; app.dirty = true; return;
  }
  // 走过的路线模式："#r,1/2"（1 变灰 2 擦除）
  if (!strcmp(f[0], "#r") && n >= 2) {
    navMapSetTrail(atoi(f[1])); nav.dirty = true; app.dirty = true; return;
  }
  if (!strcmp(f[0], "#B") && n >= 2) {
    app.brightness = constrain(atoi(f[1]), 20, 255);
    panel->setBrightness(app.brightness); return;
  }
  if (!strcmp(f[0], "#BOOT") && n >= 2) {
    Preferences pr;
    if (pr.begin("motopeek", false)) { pr.putInt("bootanim", atoi(f[1]) ? 1 : 0); pr.end(); }
    notifyText("BOOT," + String(atoi(f[1]) ? 1 : 0));
    return;
  }
  if (!strcmp(f[0], "#UNPAIR")) {                                  // 换一块圆屏：断开当前链路
    // 先回执，让 App 知道命令已收到（随后链路会被断开）
    notifyText("UNPAIR,OK");
    delay(60);
    // 断开当前手机 → onDisconnect 自动重启广播，手机端 didDisconnect 自动重扫，
    // 用户即可在系统蓝牙里选择另一块圆屏重新配对。
    BLEServer *srv = BLEDevice::getServer();
    if (srv && bleConnHandle != 0xFFFF) srv->disconnect((uint16_t)bleConnHandle);
    return;
  }
  if (!strcmp(f[0], "#?")) { notifyText("MOTOPEEK," FW_VERSION); return; }
  // 二进制包（'B' 文字图片 / 'M' 地图块）暂不解码，仅记录长度
  if (line[0] == 'B' || line[0] == 'M') return;
}

// 检查缓冲区末尾是否是不完整的多字节 UTF-8 序列（可能是跨包切断的中文）
static bool cmdEndsWithPartialUtf8() {
  if (!cmdLen) return false;
  uint8_t c = (uint8_t)cmdBuf[(int)cmdLen - 1];
  if      ((c & 0xE0) == 0xC0) return true;   // 2 字节头却缺续字节
  else if ((c & 0xF0) == 0xE0) { /* 3 字节头，下面统一判断 */ }
  else if ((c & 0xF8) == 0xF0) { /* 4 字节头，下面统一判断 */ }
  else if ((c & 0xC0) != 0x80) return false;  // ASCII 结尾，完整
  // 从末尾往前数续字节，判断是否凑够一个完整字符
  int have = 0;
  for (int j = (int)cmdLen - 1; j >= 0 && ((uint8_t)cmdBuf[j] & 0xC0) == 0x80; j--) have++;
  int lead = (int)cmdLen - 1 - have;
  if (lead < 0) return true;
  uint8_t h = (uint8_t)cmdBuf[lead];
  int need = (h & 0xE0) == 0xC0 ? 2 : (h & 0xF0) == 0xE0 ? 3 : (h & 0xF8) == 0xF0 ? 4 : 1;
  return have < need - 1;
}

void feedProtocol(const uint8_t *data, size_t len) {
  if (len) {
    lastRxMs = millis();
    if (staleShown) { staleShown = false; navDirty = true; }   // 收到任意手机数据，清掉数据中断提示
  }
  if (len && data[0] == 'V') { feedCover(data, len); return; }   // Peek 专辑封面二进制包
  if (len && data[0] == 'B') { navMapBitmap(data, len); return; } // NAV 文字位图（大箭头页路名/底部）
  if (len && data[0] == 'M') {                                   // bulk：type=3 光栅 / 2 路线 / 4 原路线
    if (len >= 2 && (data[1] == 2 || data[1] == 3 || data[1] == 4)) navMapBulk(data, len);
    else handleMapBulk(data, len);                               // type=1 老 Peek 语义网格兼容
    return;
  }
  for (size_t i = 0; i < len; i++) {
    char c = (char)data[i];
    if (c == '\n' || c == '\r') {
      if (cmdLen) {
        cmdBuf[cmdLen] = 0;
        handleCommand(cmdBuf);
        cmdLen = 0;
      }
    } else if (cmdLen < sizeof(cmdBuf) - 1) {
      cmdBuf[cmdLen++] = c;
    }
  }
  if (cmdLen && len && data[len - 1] != '\n' && data[len - 1] != '\r') {
    // App 可能一包一条命令且不带换行：短包直接结算
    if (cmdLen < 256 && (cmdBuf[0] == '#' || cmdBuf[0] == 'P' || cmdBuf[0] == 'C') &&
        !cmdEndsWithPartialUtf8()) {   // UTF-8 中文被跨包切断时不结算，等下一包续上
      cmdBuf[cmdLen] = 0;
      handleCommand(cmdBuf);
      cmdLen = 0;
    }
  }
}
