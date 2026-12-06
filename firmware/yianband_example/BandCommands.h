#pragma once
#include <stddef.h>
#include <string.h>

enum class BandCommand { none, sosOn, sosOff, mute, ack };

// The app sends newline-delimited JSON; UART callbacks may split/combine frames.
// Only these small, whitespace-insensitive control frames are accepted.
struct BandCommands {
  char line[64] = {};
  size_t used = 0;
  bool overflow = false;
  uint16_t ackSeq = 0;   // 最近一次回执 {"t":"ok","q":N} 的 N

  void reset() { used = 0; overflow = false; }

  BandCommand push(char c) {
    if (c != '\n') {
      if (c == ' ' || c == '\t' || c == '\r') return BandCommand::none;
      if (used + 1 < sizeof(line)) line[used++] = c;
      else overflow = true;
      return BandCommand::none;
    }
    line[used] = 0;
    BandCommand result = BandCommand::none;
    if (!overflow) {
      if (!strcmp(line, "{\"t\":\"sos-on\"}")) result = BandCommand::sosOn;
      else if (!strcmp(line, "{\"t\":\"sos-off\"}")) result = BandCommand::sosOff;
      else if (!strcmp(line, "{\"t\":\"mute\"}")) result = BandCommand::mute;
      else if (parseAck(line)) result = BandCommand::ack;
    }
    reset();
    return result;
  }

 private:
  // {"t":"ok","q":N}
  bool parseAck(const char* s) {
    static const char prefix[] = "{\"t\":\"ok\",\"q\":";
    const size_t n = sizeof(prefix) - 1;
    if (strncmp(s, prefix, n)) return false;
    const char* p = s + n;
    if (*p < '0' || *p > '9') return false;
    unsigned long v = 0;
    while (*p >= '0' && *p <= '9') {
      v = v * 10 + (unsigned long)(*p - '0');
      ++p;
      if (v > 65535UL) return false;
    }
    if (strcmp(p, "}")) return false;
    ackSeq = (uint16_t)v;
    return true;
  }
};
