// MotoPeek - 独立重写的 1.75 寸圆屏固件
// 四页：音乐控制 / 主页导航 / 天气 / 胎压监测（危险报警自动跳转）
// 开机动画：BENDA + ROCK300 + 灰石300 线稿 + 彩虹环（3 秒）
#include <U8g2lib.h>          // 让 Arduino_GFX 启用 u8g2 中文字体支持
#include "Config.h"
#include "Gfx.h"
#include "RealMap.h"
#include "BootAnim.h"
#include "Protocol.h"
#include "BleLink.h"
#include "AmsRuntime.h"
#include "NavPort/NavPort.h"   // NAV 导航模块：仅移植地图/路线/HUD，Peek 页面保持不变
#include "Pages.h"
#include "Tpms.h"
#include "CoverArt.h"

// AXP2101 单字节寄存器读取；0xFF 表示读失败（电量 0~100 不会用到 0xFF）
static uint8_t axpRead(uint8_t reg) {
  Wire.beginTransmission(0x34);
  Wire.write(reg);
  if (Wire.endTransmission() != 0) return 0xFF;
  if (Wire.requestFrom(0x34, (uint8_t)1) && Wire.available()) return Wire.read();
  return 0xFF;
}
// AXP2101 单字节写：用于使能/清除 PWR 键的短按 IRQ（不动关机定时寄存器）
static bool axpWrite(uint8_t reg, uint8_t value) {
  Wire.beginTransmission(0x34);
  Wire.write(reg); Wire.write(value);
  return Wire.endTransmission() == 0;
}

static void batteryPoll() {
  // 电量百分比：AXP2101 BAT_PERCENT = 0xA4
  int v = axpRead(0xA4);
  if (v >= 0 && v <= 100) app.battery = v;

  // 充电状态：AXP2101 STATUS2 = 0x01，bit0~2 = chargePhase
  //   0=未充电，1=预充，2/3=快充，4=充满终止
  // 与老版 MotoNav 的 AXP2101Charger::getStatus() 判断一致
  int st2 = axpRead(0x01);
  if (st2 != 0xFF) {
    uint8_t phase = st2 & 0x07;
    bool nowCharging = (phase >= 1 && phase <= 3);
    if (nowCharging != app.charging) {
      app.charging = nowCharging;
      app.dirty = true;   // 插上/拔下充电器立刻刷新图标
    }
  }
}

// 音量改由两个实体键控制（仅音乐页生效）：
//   BOOT 键(GPIO0) 短按 → 音量 -5
//   PWR  键(AXP2101) 短按 → 音量 +5
// 其它页面保持原逻辑：BOOT 键在胎压危险时短按仍可消警；PWR 键不改（长按 5 秒关机由芯片硬件完成）。
static void musicVolumeStep(int delta) {
  music.volume = constrain(music.volume + delta, 0, 100);
  music.volLocalUntil = millis() + 1200;   // 抑制 App 迟到的旧 #VOL 回显
  music.volShowUntil  = millis() + 2200;   // 弹出右侧半弧，2.2s 后自动消失
  music.dirty = true;
  notifyText("T,M,V," + String(music.volume));
}

static void bootKeyPoll() {
  static bool down = false;
  static uint32_t downAt = 0;
  bool pressed = digitalRead(0) == LOW;
  if (pressed && !down) { down = true; downAt = millis(); }
  else if (!pressed && down) {
    down = false;
    uint32_t held = millis() - downAt;
    if (held < 80 || held >= 1500) return;   // 只认短按
    if (app.page == PAGE_MUSIC) musicVolumeStep(-5);   // 音乐页：音量减
    else if (tpms.dangerConfirmed) tpmsTap(0, 0);      // 其它页：保留胎压消警
  }
}

// AXP2101 PWR 键短按检测：读 0x49 的按键 IRQ（bit2/3），只清标志不动 power-off 定时。
// 长按 5 秒关机是芯片硬件行为，固件不干预，照常生效。
static bool pwrKeyReady = false;
static void pwrKeyInit() {
  if (axpRead(0x03) != 0x4A) return;          // 确认是 AXP2101
  int en = axpRead(0x41), st = axpRead(0x49);
  if (en < 0 || st < 0) return;
  if (st & 0x0C) axpWrite(0x49, (uint8_t)(st & 0x0C));  // 清掉上电残留的按键 IRQ
  axpWrite(0x41, (uint8_t)(en | 0x0C));                 // 使能 PWRON 下降/上升沿 IRQ
  pwrKeyReady = true;
}
static void pwrKeyPoll() {
  if (!pwrKeyReady) pwrKeyInit();
  if (!pwrKeyReady) return;
  int st = axpRead(0x49);
  if (st < 0 || !(st & 0x0C)) return;
  axpWrite(0x49, (uint8_t)(st & 0x0C));       // 清 IRQ 标志
  if ((st & 0x0C) == 0x08 && app.page == PAGE_MUSIC) musicVolumeStep(+5);  // 松开沿=短按
}

void setup() {
  Serial.begin(115200);
  Serial.setTxTimeoutMs(0);
  Serial.printf("\n%s %s starting\n", FW_NAME, FW_VERSION);
  Wire.begin(IIC_SDA, IIC_SCL);
  pinMode(0, INPUT_PULLUP);

  if (!gfxInit()) { Serial.println("display init FAILED"); return; }
  coverInit();
  rmapInit();       // Peek 原语义网格缓冲（保留兼容）
  navMapInit();     // NAV 光栅地图/路线/HUD 缓冲
  touchInit();
  alarmInit();
  batteryPoll();

  Preferences pr;
  bool showBoot = true;
  if (pr.begin("motopeek", true)) {
    showBoot = pr.getInt("bootanim", 1) != 0;
    hidMusicMode = pr.getBool("hidmusic", true);   // 默认开启 AMS/HID 零操作音乐
    pr.end();
  }
  if (showBoot) playBootAnim();

  bleInit();
  tpmsScanInit();
  renderCurrentPage();
  Serial.println("MotoPeek ready");
}

void loop() {
  bootKeyPoll();   // BOOT 键短按：音乐页音量减 / 其它页胎压消警
  pwrKeyPoll();    // PWR 键短按：音乐页音量加
  touchPoll();
  tpmsTick();
  hidMediaTick();   // HID 媒体键：非阻塞按下/释放
  amsLoop();        // AMS GATT 客户端调度 + A6 帧回传
  navMapPoll();     // NAV 光栅分片解码 + 转向环动画 + K 回执

  // 与 MotoNav 一致：导航中 10 秒收不到手机数据就标记「数据中断」，
  // 不再让旧车标/转向环继续假装实时；恢复收数时由 feedProtocol 自动清掉。
  if (inNav && bleConnected && !staleShown && millis() - lastRxMs > STALE_MS) {
    staleShown = true; navDirty = true;
  }

  // 认证超时：连上 60 秒还没通过配对码验证就断开，让自己的手机能连
  if (bleConnected && !bleAuthed && bleConnHandle != 0xFFFF && millis() - bleConnAt > AUTH_TIMEOUT_MS) {
#if defined(CONFIG_NIMBLE_ENABLED)
    ble_gap_terminate(bleConnHandle, BLE_ERR_REM_USER_CONN_TERM);
#endif
    bleConnAt = millis();
  }

  static uint32_t lastBat = 0;
  if (millis() - lastBat > 5000) { lastBat = millis(); batteryPoll(); }

  bool need = app.dirty || music.dirty || weather.dirty || nav.dirty || tpms.dirty || pairReq;
  if (dragActive || animActive) need = true;  // 跟手拖动 / 收尾动画：每帧都重绘（跟手关键）
  // 危险闪烁 / 时钟刷新
  if (app.page == PAGE_TPMS && tpms.dangerConfirmed && millis() - app.redrawAt >= 250) need = true;
  // 主页（PAGE_HOME）：导航中原版 2.5D 每像素多做一次抬升采样，降到 ~10fps 保证每帧画完不拖尾；
  // 其它主题保持 ~12fps；非导航的马里奥动画仍 ~11fps。
  uint32_t navFrameMs = (nav.active && themeIdx == 0) ? 100 : 80;
  if (app.page == PAGE_HOME && nav.active && millis() - app.redrawAt >= navFrameMs) need = true;
  else if (app.page == PAGE_HOME && millis() - app.redrawAt >= 90) need = true;
  // 天气页改为 MotoNav 同款静态黑底矢量风格，不再需要动态背景逐帧刷新。
  // 仅当天气数据更新(weather.dirty)时才重绘，省电且避免无谓全屏刷屏。
  // 音乐页背景旋转：每帧推进绝对角度（基于累计播放时间，帧率波动也不抖），
  // 播放时约 30fps 重绘（原 18fps/55ms 逐帧感明显）。离屏渲染不推进角度，切页不跳帧。
  bool musicVisiblePlaying = (app.page == PAGE_MUSIC && music.playing);
  coverAdvance(musicVisiblePlaying);
  if (musicVisiblePlaying && millis() - app.redrawAt >= 33) need = true;
  // 音量半弧：显示期间持续重绘（用于最后 0.5s 淡出），到期后多画一帧彻底清除
  if (app.page == PAGE_MUSIC && music.volShowUntil) {
    if (millis() < music.volShowUntil) {
      if (millis() - app.redrawAt >= 33) need = true;
    } else {
      music.volShowUntil = 0; need = true;   // 到期：清标志并刷一帧抹掉半弧
    }
  }
  if (need) { app.redrawAt = millis(); renderCurrentPage(); }
  // 音乐播放时缩短主循环空转延时，给 30fps 渲染留出时间预算（其它页保持 10ms 省电）
  delay(musicVisiblePlaying ? 2 : 10);
}
