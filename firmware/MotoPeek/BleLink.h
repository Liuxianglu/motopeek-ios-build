#pragma once
// MotoPeek 蓝牙链路：Nordic UART 服务 + 配对认证 + HID 媒体键 + AMS 客户端
// 手机 App 写 RX 推送数据；圆屏经 TX 回传文本与 AMS A6 二进制帧。
#include "Config.h"
#include "HidMediaKeys.h"
#include "AppleMediaClient.h"
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <BLEHIDDevice.h>
#include <BLESecurity.h>

BLECharacteristic *txChar = nullptr;
BLEServer *bleServer = nullptr;
BLEHIDDevice *mediaHid = nullptr;
BLECharacteristic *mediaInput = nullptr;

void feedProtocol(const uint8_t *data, size_t len);   // Protocol.h

// ---- 配对码：仅在开机配对窗口内显示；首次配对一定允许 ----
static int bondCount() {
  int n = 0;
#if defined(CONFIG_NIMBLE_ENABLED)
  ble_store_util_count(BLE_STORE_OBJ_TYPE_OUR_SEC, &n);
#endif
  return n;
}
static bool pairingAllowed() { return millis() < PAIR_WINDOW_MS || bondCount() == 0; }

class PeekSecCB : public BLESecurityCallbacks {
  uint32_t onPassKeyRequest() { return 0; }
  void onPassKeyNotify(uint32_t k) {
    pairCode = k; pairLocked = !pairingAllowed(); pairDone = false; pairReq = true;
  }
  bool onSecurityRequest() { return true; }
  bool onConfirmPIN(uint32_t pin) { return false; }
  bool onAuthorizationRequest(uint16_t connHandle, uint16_t attrHandle, bool isRead) { return true; }
#if defined(CONFIG_NIMBLE_ENABLED)
  void onAuthenticationComplete(ble_gap_conn_desc *d) {
    bool ok = d && d->sec_state.encrypted && d->sec_state.authenticated;
    if (ok) { bleAuthed = true; bleAuthAt = millis(); }
    pairOk = ok; pairDone = true;
    Serial.printf("MotoPeek: auth complete ok=%d\n", ok ? 1 : 0);
  }
#endif
};

class PeekRxCB : public BLECharacteristicCallbacks {
 public:
  void onWrite(BLECharacteristic *c) override {
    size_t n = c->getLength();
    if (!n || !c->getData()) return;
    feedProtocol(c->getData(), n);
  }
};

// ---- HID 媒体键回调 ----
class PeekHidInputCB : public BLECharacteristicCallbacks {
 public:
#if defined(CONFIG_NIMBLE_ENABLED)
  void onSubscribe(BLECharacteristic *, ble_gap_conn_desc *desc, uint16_t value) override {
    extern volatile bool hidSubscribed;
    extern volatile uint16_t hidSubscriber;
    extern volatile uint32_t hidSessionEpoch;
    hidSubscriber = desc ? desc->conn_handle : 0xFFFF;
    hidSubscribed = (value & 1) != 0; ++hidSessionEpoch;
  }
#endif
  void onStatus(BLECharacteristic *, Status status, uint32_t) override {
    extern volatile bool hidNotifyAccepted;
    hidNotifyAccepted = status == SUCCESS_NOTIFY;
  }
};

// ---- 连接状态：追踪句柄 / 加密 / 会话代次 ----
class PeekServerCB : public BLEServerCallbacks {
  void onConnect(BLEServer *) override {
    app.connected = true; app.lastMsg = millis(); app.dirty = true;
    bleConnAt = millis();
    bleConnected = true;
    ++mediaConnectionEpoch;
    bleAuthed = false;
    extern volatile bool hidSubscribed;
    extern volatile bool hidSuspended;
    extern volatile bool hidReportMode;
    extern volatile uint32_t hidSessionEpoch;
    hidSubscribed = false; hidSubscriber = 0xFFFF;
    hidSuspended = false; hidReportMode = true; ++hidSessionEpoch;
    Serial.println("MotoPeek: phone connected");
  }
#if defined(CONFIG_NIMBLE_ENABLED)
  void onConnect(BLEServer *, ble_gap_conn_desc *desc) override {
    if (desc) bleConnHandle = desc->conn_handle;
  }
#endif
  void onDisconnect(BLEServer *) override {
    app.connected = false;
    bleConnected = false;
    bleAuthed = false;
    bleConnHandle = 0xFFFF;
    ++mediaConnectionEpoch;
    music.have = false;
    music.amsActive = false;
    nav.active = false;
    extern volatile bool hidSubscribed;
    extern volatile uint32_t hidSessionEpoch;
    hidSubscribed = false; hidSubscriber = 0xFFFF; ++hidSessionEpoch;
    app.dirty = true;
    Serial.println("MotoPeek: phone disconnected");
    delay(200);
    BLEDevice::startAdvertising();
  }
};

void notifyText(const String &s) {
  if (!txChar || !app.connected) return;
  txChar->setValue((uint8_t *)s.c_str(), s.length());
  txChar->notify();
}

// 二进制帧回传（AMS A6 帧），不做文本换行
void notifyBytes(const uint8_t *data, size_t len) {
  if (!txChar || !app.connected || !data || !len) return;
  txChar->setValue((uint8_t *)data, len);
  txChar->notify();
}

void bleInit() {
  BLEDevice::init(app.bleName);
  BLEDevice::setMTU(517);
#if defined(CONFIG_NIMBLE_ENABLED)
  ble_gap_set_prefered_default_le_phy(BLE_GAP_LE_PHY_1M_MASK | BLE_GAP_LE_PHY_2M_MASK,
                                      BLE_GAP_LE_PHY_1M_MASK | BLE_GAP_LE_PHY_2M_MASK);
  ble_gap_write_sugg_def_data_len(251, 2120);
#endif
  // 配对验证：圆屏显示 6 位随机码，绑定 + MITM + 安全连接
  BLESecurity *sec = new BLESecurity();
  sec->setCapability(ESP_IO_CAP_OUT);
  sec->setAuthenticationMode(true, true, true);
  sec->setPassKey(false);
  sec->regenPassKeyOnConnect(true);
  BLEDevice::setSecurityCallbacks(new PeekSecCB());

  bleServer = BLEDevice::createServer();
  bleServer->setCallbacks(new PeekServerCB());
  BLEService *svc = bleServer->createService(SERVICE_UUID);
  BLECharacteristic *rx = svc->createCharacteristic(
      RX_UUID, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR
#if defined(CONFIG_NIMBLE_ENABLED)
               | BLECharacteristic::PROPERTY_WRITE_ENC | BLECharacteristic::PROPERTY_WRITE_AUTHEN
#endif
  );
  rx->setCallbacks(new PeekRxCB());
  txChar = svc->createCharacteristic(TX_UUID, BLECharacteristic::PROPERTY_NOTIFY);
  txChar->addDescriptor(new BLE2902());
  svc->start();

  // HID 媒体键服务（让 iPhone 系统识别为蓝牙遥控器）
  mediaHid = new BLEHIDDevice(bleServer);
  mediaHid->manufacturer()->setValue("MotoPeek");
  const uint8_t identity[7] = {0x01, 0xFF, 0xFF, 0x01, 0x00, 0x00, 0x01};
  mediaHid->deviceInfo()->getCharacteristic(BLEUUID((uint16_t)0x2A50))->setValue(identity, sizeof(identity));
  mediaHid->hidInfo(0, 0x02);
  mediaHid->reportMap(const_cast<uint8_t *>(HidMediaKeys::REPORT_MAP), sizeof(HidMediaKeys::REPORT_MAP));
  mediaInput = mediaHid->inputReport(HidMediaKeys::REPORT_ID);
  mediaInput->setCallbacks(new PeekHidInputCB());
  const uint8_t zero[2] = {0, 0};
  mediaInput->setValue(zero, sizeof(zero));
  mediaHid->setBatteryLevel(100);
  mediaHid->startServices();

  // AMS 客户端：注册底层 GAP 通知回调（须在 BLEDevice::init 之后）
  appleMedia.begin();

  BLEAdvertising *adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(SERVICE_UUID);
  adv->addServiceUUID(BLEUUID((uint16_t)0x1812));
  adv->setAppearance(GENERIC_HID);
  adv->setScanResponse(true);
  BLEDevice::startAdvertising();
  Serial.printf("MotoPeek advertising as %s (HID+AMS ready)\n", app.bleName);
}
