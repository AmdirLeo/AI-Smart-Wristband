import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:yian_app/ui/fall_confirm_dialog.dart';
import 'package:yian_app/ui/home_screen.dart';
import 'package:yian_app/ui/live_tab.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yian_app/ble/band_protocol.dart';
import 'package:yian_app/ble/ble_service.dart';
import 'package:yian_app/data/model_service_client.dart';
import 'package:yian_app/models/models.dart';
import 'package:yian_app/services/tts_service.dart';
import 'package:yian_app/state/app_state.dart';

class FakeApi extends ModelServiceClient {
  FakeApi() : super(baseUrl: 'http://localhost');
  final ids = <String>[];
  final cancelled = <String>[];
  Completer<void>? gate;
  bool fail = false;
  bool failCancel = false;
  bool legacy = false;
  final stored = <String, MsEvent>{};
  @override
  Future<bool> ping() async => false;
  @override
  Future<MsEvent> createSos(String id) async {
    ids.add(id);
    stored.putIfAbsent(
      id,
      () => MsEvent(
        id: id,
        kind: 'sos',
        status: legacy ? MsEventStatus.pending : MsEventStatus.helpRequested,
        createdAt: 0,
        deadline: 0,
      ),
    );
    if (fail) throw TimeoutException('response lost');
    if (gate != null) await gate!.future;
    return stored[id]!;
  }

  @override
  Future<MsEvent> cancelSos(String id) async {
    if (failCancel) throw TimeoutException('cancel response lost');
    cancelled.add(id);
    return stored[id] = stored[id]!.copyWith(
      status: MsEventStatus.cancelled,
      reason: 'wearer_cancelled',
    );
  }

  final predictCalls = <List<List<double>>>[];
  PredictResult predictResult = PredictResult(
    label: FallLabel.nonFall,
    score: 0.1,
    threshold: 0.5,
  );

  @override
  Future<PredictResult> predict(List<List<double>> samples) async {
    predictCalls.add(samples);
    return predictResult;
  }
}

class FakeSpeech extends TtsService {
  final spoken = <String>[];
  @override
  Future<void> speak(String text) async {
    spoken.add(text);
  }

  @override
  Future<void> stop() async {}
}

class TestBand extends BleService {
  final controller = StreamController<BandFrame>.broadcast(sync: true);
  final parser = BandProtocolParser();
  final sent = <String>[];
  @override
  Future<void> send(List<int> bytes) async {
    sent.add(String.fromCharCodes(bytes));
  }

  @override
  Stream<BandFrame> get frames => controller.stream;
  void receive(String chunk) {
    for (final frame in parser.push(chunk.codeUnits)) {
      controller.add(frame);
    }
  }

  @override
  void dispose() {
    controller.close();
    super.dispose();
  }
}

BandFrame event(String kind, int seq) => BandFrame('ev', {'k': kind, 'q': seq});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeApi api;
  late FakeSpeech speech;
  late TestBand band;
  late AppState state;
  bool stateDisposed = false;
  setUp(() {
    stateDisposed = false;
    api = FakeApi();
    speech = FakeSpeech();
    band = TestBand();
    state = AppState(client: api, band: band, speech: speech);
  });
  tearDown(() {
    if (!stateDisposed) state.dispose();
  });

  test(
    'SOS alarms immediately without waiting for cloud or prediction',
    () async {
      api.gate = Completer<void>();
      state.predicting = true;
      final sending = state.handleBandEvent(event('sos', 1));
      expect(state.activeEvent!.status, MsEventStatus.helpRequested);
      expect(state.events.single.result, isNull);
      expect(speech.spoken.single, contains('紧急求助'));
      expect(state.sosNeedsSync(state.activeEvent!.id), isTrue);
      api.gate!.complete();
      await sending;
      expect(state.sosNeedsSync(state.activeEvent!.id), isFalse);
      await state.handleBandEvent(event('sos', 1));
      expect(api.ids, hasLength(1));
    },
  );

  test('cancel before create response updates guardian immediately and persists later', () async {
    api.gate = Completer<void>();
    final sending = state.handleBandEvent(event('sos', 1));
    final cancelling = state.handleBandEvent(event('cancel', 2));
    expect(state.activeEvent!.status, MsEventStatus.cancelled);
    expect(speech.spoken.last, contains('老人已取消'));
    api.gate!.complete();
    await Future.wait([sending, cancelling]);
    expect(state.events.single.event.status, MsEventStatus.cancelled);
    expect(api.stored.values.single.status, MsEventStatus.cancelled);
  });

  test('failed cloud submission retains alarm and retry reuses id', () async {
    api.fail = true;
    await state.sendSos();
    final id = state.activeEvent!.id;
    expect(state.activeEvent!.status, MsEventStatus.helpRequested);
    expect(state.lastError, contains('云端同步未确认'));
    state.clearMessages();
    expect(state.sosSyncError(id), contains('response lost'));
    api.fail = false;
    await state.retrySosSync(id);
    expect(api.ids, [id, id]);
    expect(state.events, hasLength(1));
    expect(state.sosNeedsSync(id), isFalse);
  });

  test(
    'cancel after guardian dismissed alarm still updates retained record',
    () async {
      await state.sendSos();
      state.activeEvent = null;
      await state.handleBandEvent(event('cancel', 2));
      expect(state.activeEvent!.status, MsEventStatus.cancelled);
      expect(state.events, hasLength(1));
      expect(api.cancelled, hasLength(1));
    },
  );

  test(
    'failed cancellation sync retains local cancellation and can retry',
    () async {
      await state.sendSos();
      api.failCancel = true;
      await state.handleBandEvent(event('cancel', 2));
      final id = state.activeEvent!.id;
      expect(state.activeEvent!.status, MsEventStatus.cancelled);
      expect(state.sosNeedsSync(id), isTrue);
      api.failCancel = false;
      await state.retrySosSync(id);
      expect(api.stored[id]!.status, MsEventStatus.cancelled);
      expect(state.sosNeedsSync(id), isFalse);
    },
  );

  test('new SOS after a failed sync creates a new local alarm', () async {
    api.fail = true;
    await state.sendSos();
    final first = state.activeEvent!.id;
    api.fail = false;
    await state.handleBandEvent(event('sos', 2));
    expect(state.activeEvent!.id, isNot(first));
    expect(state.activeEvent!.status, MsEventStatus.helpRequested);
    expect(state.events, hasLength(2));
    expect(api.ids, [first, state.activeEvent!.id]);
    expect(speech.spoken, hasLength(2));
    expect(state.sosNeedsSync(first), isTrue);
  });

  test('new SOS after cancellation creates a new alarm', () async {
    await state.sendSos();
    await state.handleBandEvent(event('cancel', 2));
    await state.handleBandEvent(event('sos', 3));
    expect(state.events, hasLength(2));
    expect(state.events.first.event.status, MsEventStatus.helpRequested);
    expect(state.events.last.event.status, MsEventStatus.cancelled);
  });

  test('old server cannot silently reinstate confirmation flow', () async {
    api.legacy = true;
    await state.sendSos();
    expect(state.activeEvent!.status, MsEventStatus.helpRequested);
    expect(state.lastError, contains('更新服务端'));
  });

  testWidgets(
    'guardian sees alarm and cancellation with no confirmation or countdown',
    (tester) async {
      await state.sendSos();
      final ev = state.activeEvent!;
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(home: FallConfirmDialog(event: ev)),
        ),
      );
      expect(find.text('老人紧急求助'), findsOneWidget);
      expect(find.text('我已知晓'), findsOneWidget);
      expect(find.text('我没事'), findsNothing);
      expect(find.text('立即求助'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await state.handleBandEvent(event('cancel', 2));
      await tester.pump();
      expect(find.text('老人已取消 SOS'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'BLE bytes reach HomeScreen; network failure never blocks repeat alerts',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      PackageInfo.setMockInitialValues(
        appName: 'test',
        packageName: 'test',
        version: '0.2.4',
        buildNumber: '6',
        buildSignature: '',
      );
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await state.init();
      api.fail = true;
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump();
      // 模拟上一条 raw 发送中断，下一条 SOS 被拆成两个 BLE 包。
      band.receive('{"t":"raw","s":[0,');
      band.receive('{"t":"ev","k":"sos",');
      band.receive('"q":1}\n');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('老人紧急求助'), findsOneWidget);
      expect(find.textContaining('response lost'), findsWidgets);
      final first = state.activeEvent!.id;
      expect(speech.spoken, hasLength(1));
      await tester.tap(find.text('我已知晓'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('老人紧急求助'), findsNothing);
      band.receive('{"t":"ev","k":"sos","q":2}\n');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('老人紧急求助'), findsOneWidget);
      expect(state.activeEvent!.id, isNot(first));
      expect(speech.spoken, hasLength(2));
      expect(state.events, hasLength(2));
      // 同一帧重传不重复报警；新帧不受旧云端失败影响。
      band.receive('{"t":"ev","k":"sos","q":2}\n');
      await tester.pump();
      expect(state.events, hasLength(2));
      // 旧弹窗退场过程中再收到 SOS，新事件必须仍能显示。
      await tester.tap(find.text('我已知晓'));
      band.receive('{"t":"ev","k":"sos","q":3}\n');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('老人紧急求助'), findsOneWidget);
      expect(state.events, hasLength(3));
      expect(speech.spoken, hasLength(3));
      band.receive('{"t":"ev","k":"cancel","q":4}\n');
      await tester.pump();
      expect(find.text('老人已取消 SOS'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      state.dispose();
      stateDisposed = true;
    },
  );

  testWidgets('home SOS taps to start and holds 1.5 seconds to cancel', (
    tester,
  ) async {
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const MaterialApp(home: Scaffold(body: LiveTab())),
      ),
    );
    await tester.scrollUntilVisible(find.text('SOS 求助'), 300);
    await tester.tap(find.text('SOS 求助'));
    await tester.pumpAndSettle();
    expect(state.sosAlerting, isTrue);
    expect(find.text('SOS 告警中'), findsOneWidget);
    var gesture = await tester.startGesture(
      tester.getCenter(find.text('SOS 告警中')),
    );
    await tester.pump(const Duration(milliseconds: 800));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 800));
    expect(state.sosAlerting, isTrue); // early release must not cancel later
    gesture = await tester.startGesture(tester.getCenter(find.text('SOS 告警中')));
    await tester.pump(const Duration(milliseconds: 1490));
    expect(state.sosAlerting, isTrue);
    await tester.pump(const Duration(milliseconds: 60));
    expect(state.sosAlerting, isFalse);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('SOS 求助'), findsOneWidget);
    expect(band.sent.last, '{"t":"sos-off"}\n');
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'phone cancellation sends stop immediately while create is pending',
    () async {
      api.gate = Completer<void>();
      final sending = state.sendSos();
      final id = state.activeEvent!.id;
      final cancelling = state.cancelSosByWearer();
      expect(state.sosAlerting, isFalse);
      expect(state.activeEvent, isNull);
      expect(state.sosNeedsSync(id), isTrue);
      expect(band.sent, ['{"t":"sos-on"}\n', '{"t":"sos-off"}\n']);
      api.gate!.complete();
      await Future.wait([sending, cancelling]);
      expect(api.stored[id]!.status, MsEventStatus.cancelled);
      expect(state.sosNeedsSync(id), isFalse);
    },
  );

  test(
    'phone cancellation failure stays retryable after a successful create',
    () async {
      await state.sendSos();
      final id = state.activeEvent!.id;
      api.failCancel = true;
      await state.cancelSosByWearer();
      expect(state.sosAlerting, isFalse);
      expect(state.sosNeedsSync(id), isTrue);
      expect(state.sosSyncError(id), contains('cancel response lost'));
      api.failCancel = false;
      await state.retrySosSync(id);
      expect(api.stored[id]!.status, MsEventStatus.cancelled);
      expect(state.sosNeedsSync(id), isFalse);
    },
  );

  test('band SOS does not echo a second start command to the band', () async {
    await state.handleBandEvent(event('sos', 99));
    final sent = band.sent.join();
    expect(sent.contains('sos-on'), isFalse); // 不回发 sos-on：手环自己已经在告警
    expect(sent, contains('{"t":"ok","q":99}\n')); // 但必须回执，否则手环会重发
    expect(state.sosAlerting, isTrue);
  });

  test('cancel without an alarm does not fabricate a record', () async {
    await state.handleBandEvent(event('cancel', 3));
    expect(api.cancelled, isEmpty);
    expect(state.events, isEmpty);
  });

  // —— 手环端侧初筛跌倒：本地先告警 + 排队补传（不能静默丢弃） ——

  // 20Hz 的 10 秒窗口（201 行、最大间隔 0.05s、有效速率 20Hz），
  // 与服务端 pipeline 的质量门一致
  List<List<double>> tenSecondWindow() => [
    for (var i = 0; i <= 200; i++) [i * 0.05, 0.1, 0.2, 1.0, 0.0, 0.0, 0.0],
  ];

  test('窗口契约与服务端一致：9.5 秒不算就绪，10.0 秒才算', () {
    state.rawWindow = [
      for (var i = 0; i <= 190; i++) [i * 0.05, 0.1, 0.2, 1.0, 0.0, 0.0, 0.0],
    ]; // 9.5s
    expect(state.windowSeconds, closeTo(9.5, 0.01));
    expect(state.windowReady, isFalse); // 旧代码这里为 true → 服务端必然 422
    expect(state.windowProblem, contains('时长'));
    state.rawWindow = tenSecondWindow();
    expect(state.windowSeconds, closeTo(10.0, 0.01));
    expect(state.windowReady, isTrue);
    expect(state.windowProblem, isNull);
  });

  test('本地预检：间断 / 低采样率 / 时长不足都能提前识别', () {
    // 10.95 秒窗口里插一个 0.95 秒空档（>0.75s）
    final gapped = <List<double>>[
      for (var i = 0; i <= 60; i++) [i * 0.05, 0.1, 0.2, 1.0, 0.0, 0.0, 0.0],
      for (var i = 1; i <= 140; i++)
        [3.0 + 0.9 + i * 0.05, 0.1, 0.2, 1.0, 0.0, 0.0, 0.0],
    ];
    state.rawWindow = gapped;
    expect(state.windowProblem, contains('采样间断'));

    // 12.4Hz：10.48 秒只有 131 行（间隔 0.08s，未超 0.75s）
    state.rawWindow = [
      for (var i = 0; i <= 130; i++) [i * 0.08, 0.1, 0.2, 1.0, 0.0, 0.0, 0.0],
    ];
    expect(state.windowProblem, contains('采样率'));

    // 时长不足
    state.rawWindow = [
      for (var i = 0; i <= 99; i++) [i * 0.05, 0.1, 0.2, 1.0, 0.0, 0.0, 0.0],
    ];
    expect(state.windowProblem, contains('时长'));
  });

  // —— 事件回执：手环未收到 ack 会重发，App 必须回执且不重复处理 ——

  test('手环事件回执：收到 ev 帧即回 {ok,q:N}，重复帧也回执但不重复处理', () async {
    await state.handleBandEvent(event('fall', 42));
    expect(band.sent, contains('{"t":"ok","q":42}\n'));
    expect(state.bandFallPending, isTrue);

    band.sent.clear();
    await state.handleBandEvent(event('fall', 42)); // 手环重发的同一帧
    expect(band.sent, contains('{"t":"ok","q":42}\n')); // 仍然回执
    expect(state.bandFallPending, isTrue); // 但只挂起一次
  });

  test('端侧跌倒：窗口未就绪先本地告警，窗口够长后自动补传', () async {
    SharedPreferences.setMockInitialValues({});
    await state.init();
    state.serverOk = true;

    band.receive('{"t":"ev","k":"fall","i":3.42,"w":5.1,"c":0.85,"q":7}\n');
    await pumpEventQueue();
    expect(state.bandFallPending, isTrue); // 已挂起，不会丢
    expect(api.predictCalls, isEmpty); // 窗口不够，先不上传
    expect(speech.spoken, hasLength(1)); // 本地已语音告警
    expect(state.lastInfo, contains('疑似跌倒'));

    // 手环继续上报 20Hz 六轴帧 → 攒够 10 秒窗口
    for (var i = 0; i <= 200; i++) {
      band.receive('{"t":"raw","s":[${i * 0.05},0.1,0.2,1.0,0.0,0.0,0.0]}\n');
    }
    await pumpEventQueue();
    expect(api.predictCalls, hasLength(1)); // 自动补传
    expect(state.bandFallPending, isFalse);
  });

  test('端侧跌倒：有未处理事件时照样上传，但不顶掉原弹窗', () async {
    SharedPreferences.setMockInitialValues({});
    await state.init();
    state.serverOk = true;
    state.rawWindow = tenSecondWindow();
    state.activeEvent = MsEvent(
      id: 'pending-fall',
      status: MsEventStatus.pending,
      createdAt: 0,
      deadline: 1e12,
    );
    api.predictResult = PredictResult(
      label: FallLabel.suspectedFall,
      score: 0.9,
      threshold: 0.35,
      event: MsEvent(
        id: 'cloud-fall',
        status: MsEventStatus.pending,
        createdAt: 0,
        deadline: 1e12,
      ),
    );

    band.receive('{"t":"ev","k":"fall","i":3.40,"w":5.0,"c":0.85,"q":8}\n');
    await pumpEventQueue();
    expect(api.predictCalls, hasLength(1)); // 旧代码会在这里被静默丢弃
    expect(state.events, hasLength(1)); // 记录已落
    expect(state.activeEvent!.id, 'pending-fall'); // 不顶掉原有事件弹窗
    expect(state.bandFallPending, isFalse);
    expect(state.lastInfo, contains('已记录'));
  });

  test('端侧跌倒：窗口质量不合格时不发请求，只提示原因', () async {
    SharedPreferences.setMockInitialValues({});
    await state.init();
    state.serverOk = true;
    // 1Hz、间隔 1 秒的窗口：服务端必然 422（间断 >0.75s）
    state.rawWindow = [
      for (var t = 0; t <= 10; t++) [t.toDouble(), 0.1, 0.2, 1.0, 0.0, 0.0, 0.0],
    ];

    band.receive('{"t":"ev","k":"fall","i":3.40,"w":5.0,"c":0.85,"q":10}\n');
    await pumpEventQueue();
    expect(api.predictCalls, isEmpty); // 不再拿注定被拒的数据撞服务端
    expect(state.bandFallPending, isTrue); // 仍挂起，等窗口滑动后重试
    expect(state.lastInfo, contains('采样间断'));
  });

  test('端侧跌倒：云端不可达时挂起，恢复后仍能补传', () async {
    SharedPreferences.setMockInitialValues({});
    await state.init(); // FakeApi.ping() = false → 云端不可达
    state.rawWindow = tenSecondWindow();

    band.receive('{"t":"ev","k":"fall","i":3.40,"w":5.0,"c":0.85,"q":9}\n');
    await pumpEventQueue();
    expect(api.predictCalls, isEmpty);
    expect(state.bandFallPending, isTrue);
    expect(state.lastInfo, contains('挂起'));

    // 云端恢复 → 心跳/补传路径
    state.serverOk = true;
    await state.retryBandFallUpload();
    await pumpEventQueue();
    expect(api.predictCalls, hasLength(1));
    expect(state.bandFallPending, isFalse);
  });
}
