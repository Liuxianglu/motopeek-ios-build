#pragma once
// MotoPeek AMS 运行层：把 AppleMediaClient 的元数据映射到 music 状态、
// 以 A6 二进制帧回传 iOS App（App 负责补封面/歌词），并驱动 HID 媒体键队列。
// 依赖 Protocol.h（实体）与 BleLink.h（notifyBytes / mediaInput），被主程序在二者之后包含。
#include "Config.h"

// ---- HID 媒体键：非阻塞按下/释放队列 ----
bool hidMediaLinkReady() {
  return mediaInput && bleConnected && bleAuthed && hidSubscribed &&
         hidSubscriber == bleConnHandle && !hidSuspended && hidReportMode;
}
bool hidNotify(uint16_t usage) {
  if (!hidMediaLinkReady()) return false;
  uint8_t report[2]; HidMediaKeys::encode(usage, report);
  hidNotifyAccepted = false;
  mediaInput->setValue(report, sizeof(report));
  mediaInput->notify();
  // 当前 arduino-esp32 的 NimBLE 库在 notify() 内同步调用 onStatus，
  // 因此这里读到的就是本次发送结果；用它区分「BLE 已收」和「发送失败」，
  // 失败时立即重试 release，避免按键卡在按下态。
  return hidNotifyAccepted;
}
void hidMediaTick() {
  uint32_t epoch = hidSessionEpoch;
  if (hidSeenEpoch != epoch) {
    hidPulses.reset(); hidReleaseOnReady = true; hidInitialReleaseAt = 0; hidSeenEpoch = epoch;
  }
  bool linkReady = hidMediaLinkReady();
  if (!linkReady) {
    if (mediaInput) { const uint8_t zero[2] = {0, 0}; mediaInput->setValue(zero, sizeof(zero)); }
    hidPulses.reset();
    return;
  }
  if (hidReleaseOnReady) {
    // 超时兜底：若 iPhone 重启/重连后一直不接受 release(0)，不能永久 return
    // 卡死所有媒体键（表现为"关机再开机后切歌直接失灵"）。尝试超过 ~1.5s 就放行。
    if (!hidInitialReleaseAt || millis() - hidInitialReleaseAt >= 50) {
      hidInitialReleaseAt = millis();
      if (hidNotify(0)) hidReleaseOnReady = false;
    }
    if (hidReleaseOnReady && millis() - hidInitialReleaseAt >= 1500) {
      hidReleaseOnReady = false;
      hidPulses.reset();
    }
    if (hidReleaseOnReady) return;
  }
  if (!hidMusicMode) hidPulses.cancelQueued();
  HidMediaKeys::Pulses::Report report;
  if (hidPulses.poll(millis(), report)) {
    bool sent = hidNotify(report.usage);
    hidPulses.submitted(report, millis(), sent);
  }
}

void hidMediaKey(int button) {
  if (!hidMusicMode || !amsEnabled) return;      // App 转发模式由 touchPoll 发 T,M,x
  // 只能走一条通道：HID 与 AMS Remote Command 同发会让 Play/Pause 被切换两次
  // （表现为暂停键时灵时不灵）。HID 链路就绪时优先 HID；否则试 AMS；
  // AMS 也未就绪则回退给 App 转发（T,M,x），避免刚连上时按键石沉大海。
  if (hidMediaLinkReady()) {
    hidPulses.enqueue(button);
  } else if (!appleMedia.control(button)) {
    notifyText(button == 0 ? "T,M,P" : button == 1 ? "T,M,T" : "T,M,N");
  }
}

// ---- AMS 元数据 → music 状态 ----
static uint32_t lastAmsDrawAt = 0;
static int lastControlMask = -1;

void amsApplyMetadata() {
  AppleMediaClient &a = appleMedia;
  if (!hidMusicMode || !a.available) {
    if (music.amsActive) {
      music.amsActive = false;
      music.title[0] = 0; music.artist[0] = 0; music.player[0] = 0;
      music.have = false; music.dirty = true;
    }
    return;
  }
  music.amsActive = true;
  if (a.values[0].text.length()) {
    strncpy(music.title, a.values[0].text.c_str(), sizeof(music.title) - 1);
    music.title[sizeof(music.title) - 1] = 0;
  }
  if (a.values[1].text.length()) {
    strncpy(music.artist, a.values[1].text.c_str(), sizeof(music.artist) - 1);
    music.artist[sizeof(music.artist) - 1] = 0;
  }
  if (a.values[5].text.length()) {
    strncpy(music.player, a.values[5].text.c_str(), sizeof(music.player) - 1);
    music.player[sizeof(music.player) - 1] = 0;
  }
  if (a.values[3].text.length()) {
    music.total = (int)AppleMediaData::duration(a.values[3].text.c_str());
  }
  if (a.playback.known) {
    music.playing = (a.playback.state == 1);
    // 进度统一用「秒」，与 total / #MP / 显示 / 进度条保持一致。
    // AMS 的 elapsed 单位就是秒；此前误乘 1000 当毫秒，使 elapsed 远大于 total，
    // 被 constrain 顶到 total → 进度条一下就到头且不动。
    long adv = (long)((millis() - a.playbackAt) / 1000.0 * a.playback.rate);
    long sec = (long)a.playback.elapsed + adv;
    music.elapsed = constrain((int)sec, 0, music.total ? music.total : 100000);
  }
  music.have = a.values[0].text.length() > 0;
  music.actions = 7;
  music.dirty = true;
}

void amsPushSnapshot() { appleMedia.resend(); }

void amsResend() { appleMedia.resend(); }

void amsLoop() {
  // 只有加密且认证的 HID 模式链路才驱动 AMS GATT 客户端
  bool enable = amsEnabled && hidMusicMode && bleConnected && bleAuthed;
  appleMedia.tick(enable, bleConnHandle, mediaConnectionEpoch, millis());

  int mask = appleMedia.controlMask();
  if (mask != lastControlMask) { lastControlMask = mask; music.controlMask = mask; music.dirty = true; }
  if (appleMedia.controlAck) {
    music.ack = appleMedia.controlAck > 0 ? 9 : 10;
    music.ackUntil = millis() + 2500;
    appleMedia.controlAck = 0;
    music.dirty = true;
  }
  if (appleMedia.changed) {
    appleMedia.changed = false;
    amsApplyMetadata();
  }
  // 进度每秒推进重绘
  if (enable && appleMedia.available && millis() - lastAmsDrawAt >= 1000) {
    lastAmsDrawAt = millis();
    amsApplyMetadata();
  }

  // 把 A6 二进制帧分片回传 iOS App（App 负责补封面与歌词）
  uint8_t frame[160];
  size_t n = 0;
  if (appleMedia.nextFrame(frame, n, millis())) notifyBytes(frame, n);
}

// 让 AmsRuntime.h 在 touchPoll 里可替换媒体键
#define MOTOPEEK_AMS_MEDIA_KEY 1
