#include "../yianband_example/EventRetry.h"
#include <assert.h>
#include <string.h>

int main() {
  // 首发后未收到回执 → 按原样重发同一帧，最多 MAX_SENDS 次后放弃
  EventRetry r;
  const char* frame = "{\"t\":\"ev\",\"k\":\"fall\",\"i\":3.40,\"w\":5.0,\"c\":0.85,\"q\":7}\n";
  r.track(7, frame, 1000);
  assert(r.pending(7));

  char out[96];
  assert(r.update(2000, true, out, sizeof(out)) == EventRetry::Action::none); // 未到超时
  assert(r.update(2500, true, out, sizeof(out)) == EventRetry::Action::resend);
  assert(r.lastSeq == 7 && r.lastSends == 2);
  assert(!strcmp(out, frame));                                                // 帧原样重发

  assert(r.update(4000, true, out, sizeof(out)) == EventRetry::Action::resend);
  assert(r.lastSends == 3);
  assert(r.update(5500, true, out, sizeof(out)) == EventRetry::Action::resend);
  assert(r.lastSends == 4);
  assert(r.update(7000, true, out, sizeof(out)) == EventRetry::Action::giveUp); // 达上限
  assert(!r.pending(7));
  assert(r.update(9000, true, out, sizeof(out)) == EventRetry::Action::none);   // 已清理

  // 收到回执即结束等待，之后不再重发
  EventRetry ok;
  ok.track(3, frame, 0);
  assert(ok.ack(4) == false);          // 序号不匹配不算回执
  assert(ok.pending(3));
  assert(ok.ack(3) == true);
  assert(!ok.pending(3));
  assert(ok.update(9000, true, out, sizeof(out)) == EventRetry::Action::none);

  // BLE 断开时不重发（避免断开期间堆积），连上后继续
  EventRetry hold;
  hold.track(9, frame, 0);
  assert(hold.update(9000, false, out, sizeof(out)) == EventRetry::Action::none);
  assert(hold.pending(9));
  assert(hold.update(9000, true, out, sizeof(out)) == EventRetry::Action::resend);

  // 多条事件同时在等回执：各自独立，互不干扰
  EventRetry multi;
  multi.track(1, "{\"t\":\"ev\",\"k\":\"sos\",\"q\":1}\n", 0);
  multi.track(2, "{\"t\":\"ev\",\"k\":\"fall\",\"q\":2}\n", 0);
  assert(multi.pending(1) && multi.pending(2));
  assert(multi.ack(1) == true);
  assert(!multi.pending(1) && multi.pending(2));
  assert(multi.update(9000, true, out, sizeof(out)) == EventRetry::Action::resend);
  assert(multi.lastSeq == 2);

  return 0;
}
