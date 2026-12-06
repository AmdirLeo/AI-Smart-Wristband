#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

// 事件帧的可靠上报：App 收到 ev 帧后回 {"t":"ok","q":N}，收不到就按原样重发同一帧。
// 重发是安全的 —— App 按 kind:q 去重，同一序号只会处理一次。
// 手环到手机这一段没有 ACK/重传，App 在后台被挂起时事件帧会直接丢失，这里补上。
struct EventRetry {
  enum class Action { none, resend, giveUp };

  static const uint8_t  SLOTS = 4;              // 同时在等回执的事件数上限
  static const uint8_t  MAX_SENDS = 4;          // 首发 + 最多 3 次重发
  static const uint32_t ACK_TIMEOUT_MS = 1500;  // 未收到回执的重发间隔

  struct Slot {
    bool active = false;
    uint16_t seq = 0;
    uint8_t sends = 0;
    uint32_t lastSendMs = 0;
    char frame[96] = {};
  };

  Slot slots[SLOTS] = {};
  uint16_t lastSeq = 0;   // 最近一次 update 动作对应的序号（日志用）
  uint8_t lastSends = 0;  // 该序号已发送次数

  /// 记录一条刚发出、等待回执的事件帧
  void track(uint16_t s, const char* frame, uint32_t now) {
    Slot* slot = pickFree();
    slot->active = true;
    slot->seq = s;
    slot->sends = 1;
    slot->lastSendMs = now;
    strncpy(slot->frame, frame, sizeof(slot->frame) - 1);
    slot->frame[sizeof(slot->frame) - 1] = 0;
  }

  /// 收到回执：对应槽位结束等待
  bool ack(uint16_t s) {
    for (uint8_t i = 0; i < SLOTS; ++i) {
      if (slots[i].active && slots[i].seq == s) {
        slots[i].active = false;
        return true;
      }
    }
    return false;
  }

  bool pending(uint16_t s) const {
    for (uint8_t i = 0; i < SLOTS; ++i) {
      if (slots[i].active && slots[i].seq == s) return true;
    }
    return false;
  }

  /// 每次调用最多处理一个槽位（主循环每轮调用即可）。
  /// canSend=false（BLE 断开）时不动作，避免断开期间堆积重发。
  /// resend 时把要重发的原始帧写入 out。
  Action update(uint32_t now, bool canSend, char* out, size_t outLen) {
    if (!canSend) return Action::none;
    for (uint8_t i = 0; i < SLOTS; ++i) {
      Slot& s = slots[i];
      if (!s.active) continue;
      if (uint32_t(now - s.lastSendMs) < ACK_TIMEOUT_MS) continue;
      lastSeq = s.seq;
      lastSends = s.sends;
      if (s.sends >= MAX_SENDS) {
        s.active = false;                  // 放弃：不再占用槽位
        return Action::giveUp;
      }
      ++s.sends;
      s.lastSendMs = now;
      lastSends = s.sends;
      if (out && outLen) {
        strncpy(out, s.frame, outLen - 1);
        out[outLen - 1] = 0;
      }
      return Action::resend;
    }
    return Action::none;
  }

 private:
  Slot* pickFree() {
    for (uint8_t i = 0; i < SLOTS; ++i) {
      if (!slots[i].active) return &slots[i];
    }
    return &slots[0];                      // 槽位用满：覆盖最旧的一条
  }
};
