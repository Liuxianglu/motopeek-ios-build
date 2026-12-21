#pragma once
// MotoPeek - 独立重写固件：硬件与全局配置
// 仅依赖第三方库（Arduino_GFX / SensorLib / ESP32 Arduino Core），不包含原项目源码。
#include <Arduino.h>
#include <stdint.h>

#define FW_NAME "MotoPeek"
#define FW_VERSION "v1.5.19"

// ---- 微雪 ESP32-S3-Touch-AMOLED-1.75C 硬件引脚 ----
#define LCD_SDIO0 4
#define LCD_SDIO1 5
#define LCD_SDIO2 6
#define LCD_SDIO3 7
#define LCD_SCLK  38
#define LCD_CS    12
#define LCD_RESET 39
#define LCD_WIDTH 466
#define LCD_HEIGHT 466
#define CX (LCD_WIDTH / 2)

#define IIC_SDA  15
#define IIC_SCL  14
#define TP_INT   11
#define TP_RESET 40

// ---- RGB565 颜色 ----
#define C_BLACK 0x0000
#define C_WHITE 0xFFFF
#define C_GREEN 0x07E0
#define C_LIME  0xDBF4
#define C_GREY  0x7BEF
#define C_DIM   0x6B4D
#define C_CYAN  0x07FF
#define C_RED   0xF800
#define C_ORANGE 0xFD20
#define C_YELLOW 0xFFE0
#define C_TRACK 0x2945
#define C_PANEL 0x18E3

// ---- 蓝牙 Nordic UART ----
#define SERVICE_UUID "6e400001-b5a3-f393-e0a9-e50e24dcca9e"
#define RX_UUID      "6e400002-b5a3-f393-e0a9-e50e24dcca9e"
#define TX_UUID      "6e400003-b5a3-f393-e0a9-e50e24dcca9e"

// ---- 蓝牙配对 / 媒体 HID / AMS（NimBLE）----
#define PAIR_WINDOW_MS    120000UL   // 开机 2 分钟内允许配对新手机
#define AUTH_TIMEOUT_MS   60000UL    // 连上 60 秒未通过验证则断开
#define STALE_MS          10000UL    // 同 MotoNav：导航中 10 秒没有手机数据就提示「数据中断」
#define GENERIC_HID       0x03C2     // HID 设备 Appearance
// AMS 与配对链路状态（在 Protocol.h 定义实体）
extern volatile bool bleAuthed;         // 当前连接已加密并通过配对
extern volatile uint16_t bleConnHandle; // 当前连接句柄
extern volatile uint32_t mediaConnectionEpoch;
extern volatile unsigned long bleConnAt, bleAuthAt;
extern volatile uint32_t pairCode;
extern volatile bool pairReq, pairLocked, pairDone, pairOk;
extern bool hidMusicMode;               // true=HID/AMS 媒体控制，false=App 转发
extern bool amsEnabled;                 // 编译/运行开关
extern volatile bool bleConnected;      // 链路层连接状态
// HID 媒体键状态
extern volatile bool hidSubscribed, hidSuspended, hidReportMode, hidNotifyAccepted;
extern volatile uint16_t hidSubscriber;
extern volatile uint32_t hidSessionEpoch;
extern uint32_t hidSeenEpoch;
extern bool hidReadyShown, hidReleaseOnReady;
extern unsigned long hidInitialReleaseAt;
// AMS 客户端实体与调度
extern class AppleMediaClient appleMedia;
extern void hidMediaTick();
extern void amsResend();
extern void amsPushSnapshot();
extern void amsLoop();

// ---- 页面编号（左 → 右）----
enum { PAGE_MUSIC = 0, PAGE_HOME = 1, PAGE_WEATHER = 2, PAGE_TPMS = 3, PAGE_COUNT = 4 };

struct MusicState {
  bool have = false;
  bool playing = false;
  int actions = 7;
  char title[64] = {0};
  char artist[64] = {0};
  char lyric[2][64] = {{0}};
  int volume = 60;
  uint32_t volLocalUntil = 0;  // 本地音量键按下后的回显抑制期：期间忽略 #VOL，防止旧回读覆盖累加值
  uint32_t volShowUntil = 0;   // 半弧音量显示到期时间：按键/同步音量后弹出来，到点自动消失
  int elapsed = 0, total = 0;
  int ack = 0;
  uint32_t ackUntil = 0;
  int pressed = -1;
  bool amsActive = false;      // 当前曲目来自 AMS（iPhone 正在播放），非 App 推送
  char player[24] = {0};       // AMS 播放器名（网易云 / QQ 音乐…）
  int controlMask = 0;         // AMS 可用媒体键掩码
  bool dirty = true;
};

struct WeatherState {
  bool valid = false;
  char city[32] = {0};
  char desc[48] = {0};
  int temp = 0, high = 0, low = 0, humidity = 0, icon = 0;
  int forecast[6] = {0};      // 逐小时温度 / 按天最高温
  int forecastLow[6] = {0};   // 按天最低温
  int forecastIcon[6] = {0};
  int forecastHour[6] = {0};  // 逐小时时刻(0-23) / 按天星期(1-7)
  int forecastProb[6] = {-1}; // 逐小时降雨概率(%)，-1 不显示
  int forecastN = 0;
  bool hourly = false;
  char time[16] = {0};        // 数据更新时间 HH:MM（和风 QWeather）
  char extra[6][40] = {{0}};  // 附加行（兼容旧协议，天气页已精简为单页）
  bool dirty = true;
  int aqi = -1, alerts = -1, alertLevel = 0;
  int rainN = 0, rain[24] = {0};   // 分钟级降水柱（每 5 分钟，×100 mm）
};

// 胎压：0 正常 / 1 偏低 / 2 危险 / 3 离线
struct TpmsState {
  float front = 0, rear = 0;
  int frontTemp = -99, rearTemp = -99;   // 传感器温度（摄氏度）
  uint8_t frontAlarm = 3, rearAlarm = 3; // 0正常 1偏低 2危险 3离线
  bool sensorMode = false;   // 固件自身扫到 BLE 广播型传感器
  bool phoneMode = false;    // 手机 App 通过 #TP 推送（不按 12 秒判离线）
  bool manualMode = false;   // 用户在圆屏手动输入的值（OK 后保持，直到真实数据源到达）
  uint32_t lastSeen = 0;
  bool alarmLatched = false;
  bool alarmDismissed = false;
  bool dangerConfirmed = false;
  uint32_t dangerSince = 0;
  uint8_t dangerHits = 0;    // 连续危险采样计数，防单帧野值误报警
  bool alertJump = false;    // 报警自动跳转标志
  bool dirty = true;
};

struct NavState {
  bool active = false;
  char road[64] = {0};
  char instruction[96] = {0};
  char eta[24] = {0};
  char dist[24] = {0};
  int turn = 0;            // 0=直行 1=左 2=右 3=掉头 4=到达
  int speed = -1;
  int limit = -1;
  int camDist = -1;
  int routePts[10][2] = {{0}};   // 真实路线抽稀点（#RT，[0]=前方米 [1]=右侧米，相对车）
  int routeN = 0;
  bool dirty = true;
};

struct ClockState {
  char time[16] = "--:--";
  char date[24] = "";
  bool synced = false;
  uint32_t syncedAt = 0;
};

struct AppState {
  bool connected = false;
  bool authed = false;
  int page = PAGE_HOME;  int brightness = 200;
  int battery = -1;
  bool charging = false;
  uint32_t lastMsg = 0;
  uint32_t redrawAt = 0;
  bool dirty = true;
  char bleName[32] = "MotoPeek";
};

extern AppState app;
extern MusicState music;
extern WeatherState weather;
extern NavState nav;
extern ClockState clk;
extern TpmsState tpms;
extern void flushFrame();
extern void notifyText(const String &s);
extern void tpmsTick();
extern void drawTpmsPage();
extern void tpmsTap(int x, int y);
extern void tpmsEditClose();
extern bool tpmsEditActive();
extern void tpmsRestoreReality();
extern void drawPageDots();
extern void drawTurnArrow(int cx, int cy, int turn, uint16_t col);
extern void drawMusicPageNew();
extern void coverAdvance(bool visibleAndPlaying);
extern void coverInit();
extern void feedCover(const uint8_t *data, size_t len);
