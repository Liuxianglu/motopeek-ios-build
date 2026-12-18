#pragma once
// MotoPeek 第四页：胎压监测 + 危险报警自动跳转 + 扬声器报警
#include "Pages.h"
#include <driver/i2s_std.h>
#include <BLEScan.h>
#include <BLEAdvertisedDevice.h>
#include "src/audio/es8311.h"

#define TPMS_HOLD_MS      3000   // 危险需持续 3 秒才报警（防突然误报警）
#define TPMS_DANGER_HITS  6      // 且连续 6 次危险采样
#define TPMS_OFFLINE_MS  12000   // 12 秒无广播判离线（仅固件自身扫描的传感器）
// 是否启用固件自身扫描 BLE 广播型胎压传感器。
// 用户尚未安装真实传感器；宽松解析会把周围手机/手环误判成传感器，导致
// 开机"未连接→已连接→乱跳数值→误报警跳页"。默认关闭：胎压只认手机 App
// 通过 #TP 推送的数据（不推就显示未连接/0/不报警）。将来装了传感器改成 true。
#define TPMS_SENSOR_ENABLED  0
#define ALARM_RATE       16000
#define ALARM_PA_ENABLE  46

// ---- 报警音（ES8311 + 板载扬声器）----
i2s_chan_handle_t alarmTx = nullptr;
es8311_handle_t alarmCodec = nullptr;
int16_t alarmPcm[ALARM_RATE / 2];
size_t alarmSent = 0;
uint32_t alarmStartAt = 0;
bool alarmOn = false;

void alarmStop() {
  digitalWrite(ALARM_PA_ENABLE, LOW);
  if (alarmCodec) { es8311_voice_mute(alarmCodec, true); es8311_delete(alarmCodec); alarmCodec = nullptr; }
  if (alarmTx) { i2s_channel_disable(alarmTx); i2s_del_channel(alarmTx); alarmTx = nullptr; }
}
void alarmInit() {
  pinMode(ALARM_PA_ENABLE, OUTPUT);
  digitalWrite(ALARM_PA_ENABLE, LOW);
  for (int i = 0; i < ALARM_RATE / 2; i++) {
    float t = i / (float)ALARM_RATE;
    alarmPcm[i] = t < 0.25f ? (int16_t)(12000.0f * sinf(2.0f * PI * 880.0f * t)) : 0;
  }
  i2s_chan_config_t ch = I2S_CHANNEL_DEFAULT_CONFIG(I2S_NUM_AUTO, I2S_ROLE_MASTER);
  ch.dma_desc_num = 12; ch.dma_frame_num = 512;
  if (i2s_new_channel(&ch, &alarmTx, nullptr) != ESP_OK) { alarmTx = nullptr; return; }
  i2s_std_config_t cfg = {};
  cfg.clk_cfg = I2S_STD_CLK_DEFAULT_CONFIG(ALARM_RATE);
  cfg.slot_cfg = I2S_STD_PHILIPS_SLOT_DEFAULT_CONFIG(I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_STEREO);
  cfg.gpio_cfg.mclk = GPIO_NUM_16;
  cfg.gpio_cfg.bclk = GPIO_NUM_9;
  cfg.gpio_cfg.ws = GPIO_NUM_45;
  cfg.gpio_cfg.dout = GPIO_NUM_8;
  cfg.gpio_cfg.din = I2S_GPIO_UNUSED;
  if (i2s_channel_init_std_mode(alarmTx, &cfg) != ESP_OK || i2s_channel_enable(alarmTx) != ESP_OK) {
    alarmStop(); return;
  }
  alarmCodec = es8311_create(0, ES8311_ADDRESS_0);
  es8311_clock_config_t clock = { false, false, true, ALARM_RATE * 256, ALARM_RATE };
  if (!alarmCodec ||
      es8311_init(alarmCodec, &clock, ES8311_RESOLUTION_16, ES8311_RESOLUTION_16) != ESP_OK ||
      es8311_voice_volume_set(alarmCodec, 60, nullptr) != ESP_OK) { alarmStop(); return; }
  Wire.beginTransmission(ES8311_ADDRESS_0);
  Wire.write(0x0e); Wire.write(0xff);
  Wire.endTransmission();
  Serial.println("MotoPeek: alarm audio ok");
}
void alarmStart() {
  if (!alarmTx) return;
  alarmSent = 0; alarmStartAt = millis(); alarmOn = true;
  panel->setBrightness(app.brightness);
  digitalWrite(ALARM_PA_ENABLE, HIGH);
}

// ---- 广播型胎压传感器解析 ----
static inline uint16_t rd16be(const uint8_t *p) { return (uint16_t)(((uint16_t)p[0] << 8) | p[1]); }
static inline uint32_t rd32le(const uint8_t *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static bool plausible(float b, int t) { return b > 0.3f && b < 9.0f && t > -30 && t < 90; }

bool parseTpms(const uint8_t *d, int n, float &bar, int &temp) {
  if (n < 6) return false;
  if (n >= 18 && d[0] == 0x00 && d[1] == 0x01 && d[2] >= 0x80 && d[2] <= 0x83) {
    float b = rd32le(d + 8) / 100000.0f;
    int t = (int)(rd32le(d + 12) / 100.0f);
    if (plausible(b, t)) { bar = b; temp = t; return true; }
  }
  for (int off = 0; off <= 2; off += 2) {
    if (n >= off + 7) {
      const uint8_t *p = d + off;
      float v = p[1] / 10.0f;
      int t = (int)(int8_t)p[2];
      if (v > 1.0f && v <= 3.7f && t > -30 && t < 90) {
        uint16_t raw = rd16be(p + 3);
        float c[4] = { raw / 10000.0f, raw / 1000.0f, (raw / 10.0f) / 14.5038f, raw / 100.0f };
        for (float b : c) if (plausible(b, t)) { bar = b; temp = t; return true; }
      }
    }
    if (n >= off + 6) {
      const uint8_t *p = d + off;
      float v = p[0] / 10.0f;
      int t = (int)(int8_t)p[1];
      if (v > 1.0f && v <= 3.7f && t > -30 && t < 90) {
        uint16_t raw = rd16be(p + 2);
        float c[4] = { raw / 10000.0f, raw / 1000.0f, (raw / 10.0f) / 14.5038f, raw / 100.0f };
        for (float b : c) if (plausible(b, t)) { bar = b; temp = t; return true; }
      }
    }
  }
  return false;
}

// 两个 MAC 槽位：先认领的当"前轮"，第二个当"后轮"
static String sensorAddr[2] = {"", ""};
static uint32_t sensorLast[2] = {0, 0};
static float sensorBar[2] = {0, 0};

class PeekAdvCB : public BLEAdvertisedDeviceCallbacks {
  void onResult(BLEAdvertisedDevice dev) override {
#if !TPMS_SENSOR_ENABLED
    (void)dev;   // 未安装真实传感器：完全忽略 BLE 广播，杜绝误判/误报警
    return;
#endif
    if (!dev.haveManufacturerData()) return;
    String md = dev.getManufacturerData();
    float bar; int temp;
    if (!parseTpms((const uint8_t *)md.c_str(), (int)md.length(), bar, temp)) return;
    String addr = dev.getAddress().toString().c_str();
    int slot = -1;
    if (sensorAddr[0] == addr) slot = 0;
    else if (sensorAddr[1] == addr) slot = 1;
    else if (!sensorAddr[0].length() || millis() - sensorLast[0] > TPMS_OFFLINE_MS) slot = 0;
    else if (!sensorAddr[1].length() || millis() - sensorLast[1] > TPMS_OFFLINE_MS) slot = 1;
    if (slot < 0) return;
    sensorAddr[slot] = addr;
    sensorLast[slot] = millis();
    // 中值式平滑，防单帧野值误报警
    if (sensorBar[slot] > 0 && fabsf(bar - sensorBar[slot]) > 0.3f)
      bar = sensorBar[slot] + (bar > sensorBar[slot] ? 0.3f : -0.3f);
    sensorBar[slot] = bar;
    if (slot == 0) {
      tpms.front = bar; tpms.frontTemp = temp;
      tpms.frontAlarm = bar <= 1.85f ? 2 : bar < 2.0f ? 1 : 0;
    } else {
      tpms.rear = bar; tpms.rearTemp = temp;
      tpms.rearAlarm = bar <= 1.85f ? 2 : bar < 2.0f ? 1 : 0;
    }
    tpms.sensorMode = true;
    tpms.phoneMode = false;
    tpms.manualMode = false;         // 真实传感器到了，退出手动模式
    tpmsEditClose();                 // 真实传感器到了，自动退出手动输入
    tpms.lastSeen = millis();
    tpms.dirty = true;
  }
};

void tpmsScanInit() {
#if !TPMS_SENSOR_ENABLED
  Serial.println("MotoPeek: TPMS BLE scan DISABLED (no sensor installed)");
  return;
#endif
  BLEScan *scan = BLEDevice::getScan();
  if (!scan) return;
  scan->setAdvertisedDeviceCallbacks(new PeekAdvCB());
  scan->setActiveScan(true);
  scan->setInterval(100);
  scan->setWindow(99);
  scan->start(0, nullptr, false);
  Serial.println("MotoPeek: TPMS scan started");
}

// ---- 报警判定 + 自动跳转 ----
bool tpmsEditActive();  // 前置声明：定义在手动输入区
void tpmsTick() {
  uint32_t now = millis();
  // 12 秒无广播判离线，只对固件自己扫描的传感器生效；手机 #TP 数据源不参与
  if (tpms.sensorMode && !tpms.phoneMode && now - tpms.lastSeen > TPMS_OFFLINE_MS) {
    // 彻底清空离线传感器：连接标志、数值、状态一起复位。
    // 否则底部会残留"胎压传感器已连接"，数值也停留在旧值，且不受报警门控。
    sensorAddr[0] = sensorAddr[1] = "";
    sensorLast[0] = sensorLast[1] = 0;
    sensorBar[0] = sensorBar[1] = 0;
    tpms.sensorMode = false;
    tpms.front = tpms.rear = 0;
    tpms.frontTemp = tpms.rearTemp = -99;
    tpms.frontAlarm = tpms.rearAlarm = 3;
    tpms.dangerHits = 0;
    tpms.dirty = true;
    Serial.println("MotoPeek: TPMS sensor offline -> reset");
  }
  // 无任何数据源时强制 0 / 离线，杜绝误报警（手动输入模式算有效数据源，不清零）
  if (!tpms.sensorMode && !tpms.phoneMode && !tpms.manualMode && !tpmsEditActive()) {
    if (tpms.front != 0 || tpms.rear != 0 || tpms.frontAlarm != 3 || tpms.rearAlarm != 3) {
      tpms.front = tpms.rear = 0;
      tpms.frontTemp = tpms.rearTemp = -99;
      tpms.frontAlarm = tpms.rearAlarm = 3;
      tpms.dirty = true;
    }
  }
  // 只有真正有数据源且状态为 2 才算危险；离线(3)永不报警
  bool danger = (tpms.sensorMode || tpms.phoneMode || tpms.manualMode || tpmsEditActive()) &&
                (tpms.frontAlarm == 2 || tpms.rearAlarm == 2);
  // 每 500ms 采样一次，连续 6 次危险且持续 3 秒才确认，避免单帧野值/瞬断误报警
  static uint32_t lastSample = 0;
  if (now - lastSample >= 500) {
    lastSample = now;
    if (danger) { if (tpms.dangerHits < 255) tpms.dangerHits++; }
    else tpms.dangerHits = 0;
  }
  if (!danger) {
    tpms.dangerSince = 0;
    tpms.dangerHits = 0;
    tpms.dangerConfirmed = false;
    tpms.alertJump = false;
    tpms.alarmLatched = false;
    tpms.alarmDismissed = false;
    if (alarmOn) { alarmStop(); alarmOn = false; }
    return;
  }
  if (!tpms.dangerSince) tpms.dangerSince = now;
  if (!tpms.dangerConfirmed) {
    if (now - tpms.dangerSince < TPMS_HOLD_MS || tpms.dangerHits < TPMS_DANGER_HITS) return;
    tpms.dangerConfirmed = true;
    // 关键：无论当前在哪一页（含导航页），自动跳到胎压报警页
    tpms.alertJump = true;
    app.page = PAGE_TPMS;
    app.dirty = true;
    notifyText("T,TPMS,ALERT");
    Serial.println("MotoPeek: TPMS ALERT -> jump to TPMS page");
  }
  if (!tpms.alarmLatched && !tpms.alarmDismissed) { tpms.alarmLatched = true; alarmStart(); }
  if (!alarmOn || !alarmTx) return;
  size_t sent = 0;
  if (alarmSent < sizeof(alarmPcm))
    i2s_channel_write(alarmTx, (uint8_t *)alarmPcm + alarmSent, sizeof(alarmPcm) - alarmSent, &sent, 0);
  alarmSent += sent;
  if (now - alarmStartAt >= 500) { alarmSent = 0; alarmStartAt = now; }
}

// ---- 手动输入（沿用定稿固件的面板与 0.05 步进）----
static int editTarget = -1;
static float manualBar[2] = {2.40f, 2.35f};
void tpmsEditClose() { if (editTarget >= 0) { editTarget = -1; tpms.dirty = true; } }
bool tpmsEditActive() { return editTarget >= 0; }

// 恢复实况：退出所有"模拟/手动"数据源，回到真实状态。
// - 有真实传感器(sensorMode)：保留固件扫到的真实胎压，不清零。
// - 无真实传感器：清零 + 温度-- + 状态离线(3) + 底部显示"等待胎压传感器"。
// 同时清掉报警锁存/静音/确认/跳转，并停掉蜂鸣，避免退出模拟后仍在报警。
void tpmsRestoreReality() {
  // 只清"手机推送/手动输入"这两类模拟源；真实传感器数据一律保留。
  tpms.phoneMode = false;
  tpms.manualMode = false;
  editTarget = -1;                       // 退出可能打开的手动输入面板

  if (!tpms.sensorMode) {
    // 没有任何真实传感器：回到未连接的干净初始态
    tpms.front = tpms.rear = 0;
    tpms.frontTemp = tpms.rearTemp = -99;
    tpms.frontAlarm = tpms.rearAlarm = 3;   // 3=离线
  }
  // 清报警状态机 + 停蜂鸣（alarmStop 定义在本文上方）
  tpms.dangerSince = 0;
  tpms.dangerHits = 0;
  tpms.dangerConfirmed = false;
  tpms.alertJump = false;
  tpms.alarmLatched = false;
  tpms.alarmDismissed = false;
  if (alarmOn) { alarmStop(); alarmOn = false; }
  tpms.lastSeen = millis();
  tpms.dirty = true;
  app.dirty = true;
  Serial.println("MotoPeek: TPMS restore reality (back to live state)");
}

static bool inBox(int x, int y, int bx, int by, int bw, int bh) {
  return x >= bx && x < bx + bw && y >= by && y < by + bh;
}
static uint8_t barAlarm(float b) { return b <= 1.85f ? 2 : b < 2.0f ? 1 : 0; }

static void drawEditPanel() {
  gfx->fillRoundRect(70, 250, 326, 196, 14, 0x10E2);
  gfx->drawRoundRect(70, 250, 326, 196, 14, C_LIME);
  printCentered(editTarget == 0 ? "FRONT TIRE" : "REAR TIRE", CX, 258, 2, C_LIME);
  char val[12]; snprintf(val, sizeof(val), "%.2f", manualBar[editTarget]);
  printCentered(val, CX - 12, 286, 4, C_WHITE);
  printLeft("bar", CX - 12 + (int)strlen(val) * 12 + 6, 318, 1, C_DIM);
  gfx->fillRoundRect(150, 336, 60, 54, 10, 0x2222);
  gfx->drawRoundRect(150, 336, 60, 54, 10, C_LIME);
  printLeft("-", 170, 348, 3, C_LIME);
  gfx->fillRoundRect(256, 336, 60, 54, 10, 0x2222);
  gfx->drawRoundRect(256, 336, 60, 54, 10, C_LIME);
  printLeft("+", 272, 348, 3, C_LIME);
  gfx->fillRoundRect(180, 400, 106, 42, 10, 0x1B5A20);
  gfx->drawRoundRect(180, 400, 106, 42, 10, C_LIME);
  printCentered("OK", CX, 408, 2, C_WHITE);
}

void tpmsTap(int x, int y) {
  if (editTarget >= 0) {
    if (inBox(x, y, 150, 336, 60, 54)) {
      manualBar[editTarget] = constrain(manualBar[editTarget] - 0.05f, 0.5f, 4.0f);
      tpms.dirty = true;
    } else if (inBox(x, y, 256, 336, 60, 54)) {
      manualBar[editTarget] = constrain(manualBar[editTarget] + 0.05f, 0.5f, 4.0f);
      tpms.dirty = true;
    } else if (inBox(x, y, 180, 400, 106, 42)) {
      float f = manualBar[0], r = manualBar[1];
      tpms.front = f; tpms.rear = r;
      tpms.frontAlarm = barAlarm(f); tpms.rearAlarm = barAlarm(r);
      tpms.sensorMode = tpms.phoneMode = false;
      tpms.manualMode = true;          // 手动值作为有效数据源保持，不被下一帧清零
      editTarget = -1; tpms.dirty = true;
    } else if (!inBox(x, y, 70, 250, 326, 196)) {
      editTarget = -1; tpms.dirty = true;
    }
    return;
  }
  // 报警优先：点任意处静音
  if (tpms.dangerConfirmed) {
    tpms.alarmDismissed = true;
    if (alarmOn) { alarmStop(); alarmOn = false; }
    Serial.println("MotoPeek: alarm dismissed");
    return;
  }
  // 无真实数据源时，点卡片进入手动输入
  if (!tpms.sensorMode && !tpms.phoneMode) {
    if (inBox(x, y, 58, 246, 168, 108)) { editTarget = 0; tpms.dirty = true; }
    else if (inBox(x, y, 240, 246, 168, 108)) { editTarget = 1; tpms.dirty = true; }
  }
}

// ---- 页面绘制 ----
// 几何沿用已定稿的独立 TPMS 固件：外圈饱满环带 r223~231、摩托原尺寸居中(233,145)、
// 卡片 (58,246)/(240,246) 168x108，外侧下角到圆心约 213 < 223，不会压环也不会被圆边裁掉。
static uint16_t tpmsColor(uint8_t a) {
  return a == 0 ? C_LIME : a == 1 ? C_ORANGE : a == 2 ? C_RED : C_GREY;
}

static void tpmsCard(int x, int y, const char *label, const char *zhLabel,
                     float bar, int temp, uint8_t alarm) {
  uint16_t col = tpmsColor(alarm);
  gfx->fillRoundRect(x, y, 168, 108, 10, 0x10E2);
  gfx->drawRoundRect(x, y, 168, 108, 10, col);
  // 顶部：左中文轮位，右英文标签
  cjkText(zhLabel, x + 10, y + 3, 1, 0xC8D1C2, false);
  printLeft(label, x + 158 - (int)strlen(label) * 6, y + 5, 1, col);

  // 未连接/无数据时直接显示 0.00（用户要求），不再显示 "--"
  char val[16];
  float shown = (bar > 0 && (tpms.sensorMode || tpms.phoneMode || tpms.manualMode || tpmsEditActive())) ? bar : 0.0f;
  snprintf(val, sizeof(val), "%.2f", shown);
  printLeft(val, x + 10, y + 20, 3, col);
  printLeft("bar", x + 14 + (int)strlen(val) * 18, y + 44, 1, C_DIM);

  char tmp[24];
  if (temp > -90) snprintf(tmp, sizeof(tmp), "%d°C", temp); else snprintf(tmp, sizeof(tmp), "--°C");
  cjkText(tmp, x + 10, y + 68, 1, C_DIM, false);
  const char *st = alarm == 0 ? "正常" : alarm == 1 ? "偏低" : alarm == 2 ? "危险" : "离线";
  cjkText(st, x + 158 - cjkWidth(st, 1), y + 72, 1, col, false);

  gfx->fillRect(x + 10, y + 98, 148, 3, 0x2222);
  int w = bar <= 0 ? 0 : (int)(148 * constrain(bar / 3.2f, 0.0f, 1.0f));
  uint16_t barCol = (alarm == 2 && (millis() % 500) < 250) ? 0x2222 : col;
  gfx->fillRect(x + 10, y + 98, w, 3, barCol);
}

void drawTpmsPage() {
  fbClear(C_BLACK);
  uint8_t worst = max(tpms.frontAlarm, tpms.rearAlarm);
  uint16_t ring = tpmsColor(worst);
  if (worst == 2 && (millis() % 500) < 250) ring = C_BLACK;   // 危险 2Hz 闪烁
  // 实心整圈环带（比叠 7 层细圆更饱满、不会断续，且先画环再画卡片也不会被盖断）
  gfx->fillArc(CX, CX, 231, 223, 0, 359.9, ring);

  // 摩托线稿：原尺寸 290x160 居中，透明色跳过，不产生黑矩形
  blitScaled(BikeArt::pixels, BikeArt::W, BikeArt::H, 233, 145, BikeArt::W, BikeArt::H);

  // 顶部只在报警时显示醒目提示，平时留白，不再叠加英文/中文重复文案
  if (tpms.alertJump) printCentered("!! TIRE ALERT !!", CX, 20, 2, C_RED);

  tpmsCard(58, 246, "FRONT", "前轮", tpms.front, tpms.frontTemp, tpms.frontAlarm);
  tpmsCard(240, 246, "REAR", "后轮", tpms.rear, tpms.rearTemp, tpms.rearAlarm);

  // 下方两路连接状态（已移除冗余的常态状态文字，报警提示渠道已足够）
  if (tpms.dangerConfirmed && !tpms.alarmDismissed) cjkText("点击屏幕静音", CX, 362, 1, C_ORANGE);
  bool linked = tpms.sensorMode || tpms.phoneMode || tpms.manualMode || tpmsEditActive();
  const char *ln1 = linked ? "胎压传感器已连接" : "等待胎压传感器";
  const char *ln2 = app.connected ? "手机已连接小圆屏" : "手机未连接";
  uint16_t c1 = linked ? C_LIME : C_GREY;
  uint16_t c2 = app.connected ? C_CYAN : C_GREY;
  gfx->fillCircle(CX - cjkWidth(ln1, 1) / 2 - 12, 390, 3, c1);
  cjkText(ln1, CX, 384, 1, c1);
  gfx->fillCircle(CX - cjkWidth(ln2, 1) / 2 - 12, 408, 3, c2);
  cjkText(ln2, CX, 402, 1, c2);
  drawPageDots();
  if (editTarget >= 0) drawEditPanel();
}
