import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ble/band_protocol.dart';
import '../ble/ble_service.dart';
import '../data/model_service_client.dart';
import '../models/models.dart';
import '../services/demo_engine.dart';
import '../services/tts_service.dart';

/// 全局状态：手环连接、实时数据、六轴缓冲、跌倒识别与事件确认。
/// 服务端为团队仓库的 model_service（契约见 docs/API.md）。
class AppState extends ChangeNotifier {
  // —— 配置（shared_preferences 持久化） ——
  String serverUrl = 'http://192.168.1.100:8000';
  String accessToken = '';

  // —— 模型服务 ——
  late final ModelServiceClient api;
  bool serverOk = false;
  ServiceInfo? info;

  // —— 手环 ——
  final BleService ble;
  BandConnState bandState = BandConnState.disconnected;
  String bandName = '';
  bool bandLost = false;

  // —— 实时状态帧（BLE / 演示模式共用展示） ——
  final List<BandSample> samples = [];
  static const int _maxSamples = 120;
  BandSample? get latest => samples.isEmpty ? null : samples.last;

  // —— 六轴缓冲（docs/API.md §3：整段 10–20 秒记录） ——
  /// 行格式 [timestamp_s, ax_g, ay_g, az_g, gx_dps, gy_dps, gz_dps]
  List<List<double>> rawWindow = [];
  String rawSource = '';

  double get windowSeconds {
    if (rawWindow.length < 2) return 0;
    return (rawWindow.last[0] - rawWindow.first[0]).abs();
  }

  /// 服务端契约：共享时长必须落在 10–20 秒（pipeline.MIN_SECONDS / MAX_SECONDS）。
  /// 下界必须是 10.0：写成 9.5 会把 9.5–10.0 秒的记录发上去，服务端必然 422。
  bool get windowReady => windowSeconds >= 10.0 && windowSeconds <= 20.0;

  /// 本地预检服务端的质量门（pipeline.clean_stream / align_streams）：
  /// 时长不在 10–20 秒、相邻帧间隔超过 0.75 秒、有效采样率低于 14 Hz
  /// 都会被服务端以 422「记录质量不符合要求」拒掉。先在这里算出来：
  /// 一是给出可读原因，二是避免拿注定被拒的数据反复撞服务端。
  /// 返回 null 表示当前窗口符合服务端要求。
  String? get windowProblem {
    if (rawWindow.length < 10) return '六轴数据不足（${rawWindow.length} 行）';
    final span = windowSeconds;
    if (span < 10.0 || span > 20.0) {
      return '记录时长 ${span.toStringAsFixed(1)}s 不在 10–20s 内';
    }
    var maxGap = 0.0;
    for (var i = 1; i < rawWindow.length; i++) {
      final gap = (rawWindow[i][0] - rawWindow[i - 1][0]).abs();
      if (gap > maxGap) maxGap = gap;
    }
    if (maxGap > 0.75) {
      return '采样间断约 ${maxGap.toStringAsFixed(1)}s（超过 0.75s，蓝牙丢帧）';
    }
    final rate = (rawWindow.length - 1) / span;
    if (rate < 14.0) {
      return '有效采样率约 ${rate.round()}Hz（低于 14Hz，蓝牙带宽不足）';
    }
    return null;
  }

  // —— 识别与事件 ——
  bool predicting = false;

  // —— 手环端侧初筛跌倒：本地先告警 + 排队上传（安全告警绝不静默丢弃） ——
  bool _bandFallPending = false;
  bool _bandFallUploading = false;
  String _bandFallNote = '';
  DateTime _lastBandFallTry = DateTime.fromMillisecondsSinceEpoch(0);
  /// 是否有端侧跌倒在等待补传（UI 可据此提示）
  bool get bandFallPending => _bandFallPending;
  PredictResult? lastResult;
  final List<Recognition> events = []; // 本会话识别产生的事件（服务端无历史查询接口）
  MsEvent? activeEvent; // 正在弹窗确认的事件
  Timer? _poll;
  int? _lastBattery; // 电量只随 st 帧更新（0.5Hz），实时指标从 20Hz raw 帧推导

  // —— 一次性提示（UI 消费后 clearMessages） ——
  String? lastError;
  String? lastInfo;

  // —— 内部 ——
  final DemoEngine _demo = DemoEngine();
  final TtsService tts;
  Timer? _hbTimer;
  StreamSubscription<BandFrame>? _frameSub;
  StreamSubscription<Map<String, dynamic>>? _demoSub;
  StreamSubscription<BandConnState>? _bandStateSub;
  bool _demoOn = false;

  AppState({ModelServiceClient? client, BleService? band, TtsService? speech})
    : ble = band ?? BleService(),
      tts = speech ?? TtsService() {
    api = client ?? ModelServiceClient(baseUrl: serverUrl);
  }

  final Set<String> _seenBandEvents = {};
  final Set<String> _unsyncedSos = {};
  final Map<String, String> _sosSyncErrors = {};
  final Map<String, Future<void>> _sosSyncJobs = {};
  String? _lastSosId;
  bool _disposed = false;

  String? sosSyncError(String id) => _sosSyncErrors[id];

  bool sosNeedsSync(String id) => _unsyncedSos.contains(id);
  bool sosSyncing(String id) => _sosSyncJobs.containsKey(id);

  Future<void> handleBandEvent(BandFrame frame) {
    if (_disposed) return Future.value();
    final kind = frame.raw['k'];
    if (!const ['sos', 'cancel', 'fall'].contains(kind)) return Future.value();
    final seq = frame.raw['q'];
    if (seq is int) {
      // 先回执 {t:ok,q:N}：手环收不到 ack 会重发同一帧（重发按 kind:seq 去重，安全）。
      // 必须在去重返回之前回，否则重发永远等不到确认。
      unawaited(ble.send(BandProtocolParser.frameAck(seq)));
      if (!_seenBandEvents.add('$kind:$seq')) return Future.value();
      if (_seenBandEvents.length > 128) {
        _seenBandEvents.remove(_seenBandEvents.first);
      }
    }
    // SOS 与取消立即更新监护人界面，不排在推理或 HTTP 请求后面。
    if (kind == 'sos') return sendSos(source: 'band');
    if (kind == 'cancel') return _cancelFromBand();
    return _onBandFall(frame);
  }

  /// 手环端侧初筛的跌倒：先本地提示（语音 + 记录），再排队上传云端复核。
  /// 端侧初筛是安全告警，任何情况下都不能静默丢弃。
  Future<void> _onBandFall(BandFrame frame) async {
    if (_disposed) return;
    final gPeak = frame.numOf('i');
    final stillSec = frame.numOf('w');
    _bandFallNote = '冲击 ${gPeak.toStringAsFixed(1)}g / 静止 ${stillSec.toStringAsFixed(1)}s';
    _bandFallPending = true;
    lastError = null;
    _setInfo('手环端侧初筛：疑似跌倒（$_bandFallNote），正在上传云端确认…');
    unawaited(tts.speak('手环检测到疑似跌倒，正在上传云端确认，请立即核实老人情况。'));
    await retryBandFallUpload();
  }

  /// 上传端侧跌倒做云端识别：窗口/云端/并发任一不满足都保留待传状态，
  /// 之后由六轴帧到达或心跳兜底自动补传。
  Future<void> retryBandFallUpload() async {
    if (_disposed || !_bandFallPending || _bandFallUploading || predicting) return;

    // 窗口还不可用：直接返回，不消耗限频配额、也不发注定被拒的请求
    final problem = windowProblem;
    if (problem != null) {
      _setInfo('端侧初筛：疑似跌倒（$_bandFallNote）；$problem，窗口滑动后自动重试');
      return;
    }

    // 从这之后都会联网：记下时间，raw 帧钩子据此限频（3s），避免失败后每帧重试
    _lastBandFallTry = DateTime.now();
    _bandFallUploading = true;
    try {
      if (!serverOk) {
        await testServer();
        if (!serverOk) {
          _setInfo('端侧初筛：疑似跌倒（$_bandFallNote）；云端不可达，已挂起，恢复后自动补传');
          return;
        }
      }
      if (await runPredict(fromBandFall: true)) {
        _bandFallPending = false; // 已交给云端处理（判跌倒或判正常都算处理完）
        _bandFallNote = '';
      } else {
        _setInfo('端侧初筛：疑似跌倒（$_bandFallNote）；上传未完成，稍后自动重试'
            '${lastError == null ? '' : '：$lastError'}');
      }
    } finally {
      _bandFallUploading = false;
    }
  }

  /// 仅在文案变化时通知 UI：raw 帧 20Hz 触发检查时不会反复重建界面
  void _setInfo(String msg) {
    if (lastInfo == msg) return;
    lastInfo = msg;
    notifyListeners();
  }

  Future<void> _cancelFromBand() async {
    final rec = events.where((r) => r.event.id == _lastSosId).firstOrNull;
    final current = activeEvent;
    if (current != null &&
        !current.isSos &&
        !current.status.terminal &&
        (rec == null || current.createdAt > rec.event.createdAt)) {
      await confirmEvent(current, safe: true);
      return;
    }
    if (rec != null && rec.event.status != MsEventStatus.cancelled) {
      final ev = rec.event.copyWith(
        status: MsEventStatus.cancelled,
        reason: 'wearer_cancelled',
      );
      rec.event = ev;
      activeEvent = ev;
      _unsyncedSos.add(ev.id);
      lastInfo = '老人已取消 SOS，原告警记录保留，请核实老人情况';
      notifyListeners();
      unawaited(tts.speak('老人已取消求助，请核实老人情况。'));
      // 创建在途时，先等待同一事件落库，再补交取消，不能被迟到响应覆盖。
      final pending = _sosSyncJobs[ev.id];
      if (pending != null) await pending;
      if (!_disposed && _unsyncedSos.contains(ev.id)) await retrySosSync(ev.id);
    } else if (rec != null && _unsyncedSos.contains(rec.event.id)) {
      await retrySosSync(rec.event.id);
    } else if (activeEvent != null &&
        !activeEvent!.isSos &&
        !activeEvent!.status.terminal) {
      await confirmEvent(activeEvent!, safe: true);
    } else {
      lastInfo = '没有待取消的求助';
      notifyListeners();
    }
  }

  static String _newRequestId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final h = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  bool get demoMode => _demoOn;

  Future<void> init() async {
    await _loadPrefs();
    _frameSub = ble.frames.listen(_onFrame);
    _bandStateSub = ble.state.listen(_onBandState);
    await testServer();
    _startTimers();
  }

  // ———————————————— 配置 ————————————————
  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    serverUrl = p.getString('serverUrl') ?? serverUrl;
    accessToken = p.getString('accessToken') ?? '';
    api.configure(url: serverUrl, token: accessToken);
  }

  Future<void> savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('serverUrl', serverUrl);
    await p.setString('accessToken', accessToken);
  }

  Future<void> applyServer(String url, String token) async {
    serverUrl = url.trim();
    accessToken = token.trim();
    api.configure(url: serverUrl, token: accessToken);
    await savePrefs();
    await testServer();
  }

  // ———————————————— 模型服务连接 ————————————————
  Future<void> testServer() async {
    serverOk = await api.ping();
    if (serverOk) {
      try {
        info = await api.info();
      } on ApiException catch (e) {
        info = null;
        lastError = '服务可达但 /api/info 失败(${e.statusCode})：${e.message}';
      }
    } else {
      info = null;
    }
    notifyListeners();
  }

  void _startTimers() {
    _hbTimer ??= Timer.periodic(const Duration(seconds: 30), (_) async {
      if (!serverOk) await testServer();
      if (_bandFallPending) await retryBandFallUpload(); // 端侧跌倒补传兜底
    });
  }

  // ———————————————— 手环连接 ————————————————
  Future<void> connectBand() async {
    try {
      final ok = await ble.ensurePermissions();
      if (!ok) {
        lastError = '未授予蓝牙/定位权限，无法扫描手环';
        notifyListeners();
        return;
      }
      final results = await ble.scanForBands();
      if (results.isEmpty) {
        lastError = '未发现任何 BLE 设备，请确认手环已开机';
        notifyListeners();
        return;
      }
      if (demoMode) _setDemo(false);
      await ble.connect(results.first.device);
      bandName = ble.deviceName;
      bandLost = false;
      lastInfo = '已连接手环 $bandName';
    } catch (e) {
      lastError = '连接手环失败：$e';
    }
    notifyListeners();
  }

  Future<void> disconnectBand() async {
    await ble.disconnect();
    bandName = '';
    notifyListeners();
  }

  void _onBandState(BandConnState s) {
    if (s == BandConnState.disconnected &&
        bandState == BandConnState.connected) {
      bandLost = true;
      lastInfo = '手环连接已断开，请检查手环电量';
    }
    if (s == BandConnState.disconnected) _seenBandEvents.clear();
    bandState = s;
    notifyListeners();
  }

  // ———————————————— 演示模式 ————————————————
  void setDemoMode(bool v) => _setDemo(v);

  void _setDemo(bool v) {
    if (_demoOn == v) return;
    _demoOn = v;
    if (v) {
      if (ble.isConnected) ble.disconnect();
      _demo.start();
      _demoSub ??= _demo.frames.listen(
        (m) => _onFrame(BandFrame(m['t'] as String? ?? '', m)),
      );
      bandName = '演示模式';
      bandState = BandConnState.connected;
      bandLost = false;
      lastInfo = '演示模式已开启：可生成六轴动作记录并识别';
    } else {
      _demo.stop();
      _demoSub?.cancel();
      _demoSub = null;
      bandName = ble.isConnected ? ble.deviceName : '';
      bandState = ble.currentState;
    }
    notifyListeners();
  }

  // ———————————————— 帧处理（BLE 与演示共用） ————————————————
  void _onFrame(BandFrame f) {
    switch (f.type) {
      case 'ev':
        unawaited(handleBandEvent(f));
      case 'raw':
        // 固件按 ≥14Hz 发送的原始六轴帧（列序同 docs/API.md）
        final row = f.arr('s');
        if (row.length == 7) {
          if (rawSource != '手环六轴') {
            rawWindow.clear();
            rawSource = '手环六轴';
            samples.clear(); // 切到 raw 流后，实时指标改由 raw 推导
          }
          rawWindow.add(row);
          // 只保留最近约 19 秒，保证识别窗口在 10–20 秒契约内
          while (rawWindow.length > 2 &&
              rawWindow.last[0] - rawWindow.first[0] > 19.5) {
            rawWindow.removeAt(0);
          }
          // 端侧跌倒在等窗口时：窗口够长且距上次联网尝试 ≥3s 就自动补传
          if (_bandFallPending &&
              windowReady &&
              !predicting &&
              DateTime.now().difference(_lastBandFallTry) >=
                  const Duration(seconds: 3)) {
            unawaited(retryBandFallUpload());
          }
          // 实时指标从六轴推导（20Hz 刷新，st 帧只负责电量）
          final ax = row[1], ay = row[2], az = row[3];
          final g = sqrt(ax * ax + ay * ay + az * az);
          final pitch = atan2(-ax, sqrt(ay * ay + az * az)) * 180 / pi;
          final roll = atan2(ay, az) * 180 / pi;
          samples.add(
            BandSample(
              g: double.parse(g.toStringAsFixed(2)),
              pitch: double.parse(pitch.toStringAsFixed(1)),
              roll: double.parse(roll.toStringAsFixed(1)),
              still: (g - 1).abs() < 0.12,
              battery: _lastBattery,
            ),
          );
          if (samples.length > _maxSamples) {
            samples.removeRange(0, samples.length - _maxSamples);
          }
        }
      case 'st':
        final s = BandSample.fromJson(f.raw);
        _lastBattery = s.battery ?? _lastBattery;
        // 有 raw 流时实时页已由 raw 推导（20Hz），st 只更新电量；
        // 没有 raw 流（演示模式）时退回 st 刷新
        if (rawSource != '手环六轴') {
          samples.add(s);
          if (samples.length > _maxSamples) {
            samples.removeRange(0, samples.length - _maxSamples);
          }
        }
    }
    notifyListeners();
  }

  // ———————————————— 六轴窗口与识别 ————————————————
  /// 生成一段演示动作（跌倒/正常）并直接识别
  Future<void> demoRun({required bool fall}) async {
    rawWindow = _demo.generateWindow(fall: fall);
    rawSource = fall ? '演示·跌倒动作' : '演示·正常动作';
    notifyListeners();
    await runPredict();
  }

  /// 加载服务端公开样例（联调入口，见仓库 README「App 联调入口」）
  Future<void> loadSample(String id) async {
    if (!serverOk) {
      lastError = '云端未连接，无法加载公开样例';
      notifyListeners();
      return;
    }
    try {
      rawWindow = await api.sample(id);
      rawSource = '公开样例 $id';
      lastInfo = '已加载样例 $id（${rawWindow.length} 行），可运行识别';
    } on ApiException catch (e) {
      lastError = '样例加载失败(${e.statusCode})：${e.message}';
    }
    notifyListeners();
  }

  /// 上传当前六轴窗口做跌倒分类。
  /// [fromBandFall] = true 表示由手环端侧初筛触发：此时不受“正在展示的未处理事件”
  /// 限制（安全告警优先），但仍不会覆盖屏幕上的 SOS / 待确认事件弹窗。
  Future<bool> runPredict({bool fromBandFall = false}) async {
    if (predicting) return false;
    if (!fromBandFall && activeEvent != null && !activeEvent!.status.terminal) {
      return false;
    }
    if (rawWindow.length < 10) {
      if (!fromBandFall) {
        lastError = '还没有六轴数据：连接手环、打开演示模式或加载公开样例';
        notifyListeners();
      }
      return false;
    }
    if (!serverOk) {
      if (!fromBandFall) {
        lastError = '云端未连接，无法识别';
        notifyListeners();
      }
      return false;
    }
    final problem = windowProblem;
    if (problem != null) {
      if (!fromBandFall) {
        lastError = '记录不符合服务端要求：$problem';
        notifyListeners();
      }
      return false;
    }
    predicting = true;
    notifyListeners();
    try {
      final r = await api.predict(rawWindow);
      lastResult = r;
      final ev = r.event;
      if (ev != null) {
        events.insert(0, Recognition(result: r, event: ev));
        // 推理结果不能覆盖正在展示的 SOS，也不能顶掉未处理的事件弹窗。
        final sosOnScreen = activeEvent?.isSos == true;
        final busy = activeEvent != null && !activeEvent!.status.terminal;
        if (!sosOnScreen && !busy) {
          activeEvent = ev;
          _startPoll(ev.id);
          if (!fromBandFall) {
            // 端侧初筛在收到帧时已经播报过，避免重复播报
            await tts.speak('检测到老人疑似跌倒，请立即核实老人情况。');
          }
        } else {
          lastInfo = '云端确认：疑似跌倒已记录；当前有未处理事件，请在告警记录中查看';
        }
      } else {
        lastInfo =
            '识别：正常（分数 ${r.score.toStringAsFixed(3)} < 阈值 ${r.threshold.toStringAsFixed(3)}）';
      }
      return true;
    } on ApiException catch (e) {
      lastError = '识别失败(${e.statusCode})：${e.message}';
      return false;
    } catch (e) {
      lastError = '识别失败：$e';
      return false;
    } finally {
      predicting = false;
      notifyListeners();
    }
  }

  // ———————————————— 事件轮询与确认 ————————————————
  void _startPoll(String id) {
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 1), (_) => _pollTick(id));
  }

  Future<void> _pollTick(String id) async {
    try {
      final ev = await api.event(id);
      if (_disposed) return;
      // 较早发出的 pending 查询不能覆盖确认响应中的终态。
      final existing = events.where((r) => r.event.id == id).firstOrNull;
      if (existing != null &&
          existing.event.status.terminal &&
          !ev.status.terminal) {
        return;
      }
      _upsertEvent(ev);
      if (activeEvent?.id == id) activeEvent = ev;
      if (ev.status.terminal && activeEvent?.id == id) _poll?.cancel();
    } on ApiException catch (e) {
      if (_disposed) return;
      if (e.statusCode == 404 && activeEvent?.id == id) {
        // 事件过期/被淘汰/服务重启：结束轮询
        _poll?.cancel();
        if (activeEvent?.id == id) activeEvent = null;
        lastError = '事件已过期或服务已重启，请重新识别';
      }
    } catch (_) {
      // 网络抖动，下一秒继续
    }
    if (!_disposed) notifyListeners();
  }

  /// 确认安全（safe）或求助（help）。409 时按文档重新查询更新页面。
  Future<void> confirmEvent(MsEvent ev, {required bool safe}) async {
    try {
      final updated = await api.confirm(ev.id, safe: safe);
      if (_disposed) return;
      _upsertEvent(updated);
      if (activeEvent?.id == updated.id) activeEvent = updated;
      if (activeEvent?.id == ev.id) _poll?.cancel();
      try {
        await ble.send(BandProtocolParser.frameMute());
      } catch (_) {}
      lastInfo = safe ? '已确认安全' : '已请求帮助（模拟通知）';
      if (!safe) await tts.speak('求助已提交，将生成模拟通知。');
    } on ApiException catch (e) {
      if (_disposed) return;
      if (e.statusCode == 409) {
        lastInfo = '事件已被处理或已超时，已刷新最新状态';
        _pollTick(ev.id);
      } else if (e.statusCode == 404) {
        if (activeEvent?.id == ev.id) _poll?.cancel();
        if (activeEvent?.id == ev.id) activeEvent = null;
        lastError = '事件已过期，请重新识别';
      } else {
        lastError = '确认失败(${e.statusCode})：${e.message}';
      }
    } catch (e) {
      lastError = '确认失败：$e';
    }
    if (!_disposed) notifyListeners();
  }

  /// BLE 收到 SOS 就向监护人告警；云端同步不阻塞本机告警。
  /// source='wearer'（本机短按触发）时同步让手环震动+蜂鸣；'band'（手环按键）则手环已在告警。
  Future<void> sendSos({String source = 'wearer'}) {
    if (_disposed) return Future.value();
    // 每个新的 SOS 帧都是一次新的告警。旧事件的网络重试只通过
    // retrySosSync(id) 触发，不能吞掉老人后续按下的 SOS。
    final now = DateTime.now().millisecondsSinceEpoch / 1000;
    final ev = MsEvent(
      id: _newRequestId(),
      kind: 'sos',
      status: MsEventStatus.helpRequested,
      createdAt: now,
      deadline: now,
      reason: 'sos_button',
    );
    _poll?.cancel();
    _lastSosId = ev.id;
    events.insert(0, Recognition(event: ev));
    activeEvent = ev;
    _unsyncedSos.add(ev.id);
    lastError = null;
    lastInfo = '收到老人 SOS，请立即查看并联系老人';
    notifyListeners();
    unawaited(tts.speak('紧急求助！老人按下了 SOS，请立即查看并联系老人。'));
    if (source != 'band') {
      unawaited(ble.send(BandProtocolParser.frameSosOn())); // 手环同步震动+蜂鸣
    }
    unawaited(HapticFeedback.heavyImpact().catchError((Object _) {}));
    return retrySosSync(ev.id);
  }

  Future<void> retrySosSync(String id) {
    if (_disposed) return Future.value();
    final existing = _sosSyncJobs[id];
    if (existing != null) return existing;
    final job = _syncSos(id).whenComplete(() {
      _sosSyncJobs.remove(id);
      if (!_disposed) notifyListeners();
    });
    _sosSyncJobs[id] = job;
    notifyListeners();
    return job;
  }

  Future<void> _syncSos(String id) async {
    try {
      var remote = await api.createSos(id);
      if (_disposed) return;
      if (remote.status == MsEventStatus.pending) {
        throw StateError('服务端仍使用旧版 SOS 确认流程，请更新服务端');
      }
      final local = events.firstWhere((r) => r.event.id == id);
      if (local.event.status == MsEventStatus.cancelled) {
        remote = await api.cancelSos(id);
        if (_disposed) return;
      }
      // 取消可能在请求发出后到达，迟到的求助响应不能恢复已取消状态。
      if (local.event.status != MsEventStatus.cancelled ||
          remote.status == MsEventStatus.cancelled) {
        _upsertEvent(remote);
        if (activeEvent?.id == id) activeEvent = remote;
        _unsyncedSos.remove(id);
      }
      _sosSyncErrors.remove(id);
    } catch (e) {
      if (!_disposed) {
        final detail = e is ApiException
            ? 'HTTP ${e.statusCode}：${e.message}'
            : '$e';
        _sosSyncErrors[id] = detail;
        lastError = '本机已收到手表消息，云端同步未确认：$detail。可在告警记录中重试同步。';
      }
    }
    if (!_disposed) notifyListeners();
  }

  /// 最近一次 SOS 是否仍在告警中（未被取消）
  bool get sosAlerting {
    final rec = events.where((r) => r.event.id == _lastSosId).firstOrNull;
    return rec != null && rec.event.status == MsEventStatus.helpRequested;
  }

  /// 佩戴者长按取消：本地标记已取消 → 服务端 cancelSos → 手环停止告警
  Future<void> cancelSosByWearer() async {
    if (_disposed) return;
    final rec = events.where((r) => r.event.id == _lastSosId).firstOrNull;
    if (rec == null || rec.event.status != MsEventStatus.helpRequested) return;
    rec.event = rec.event.copyWith(
      status: MsEventStatus.cancelled,
      reason: 'wearer_cancelled',
    );
    if (activeEvent?.id == rec.event.id) activeEvent = null;
    _unsyncedSos.add(rec.event.id);
    lastInfo = 'SOS 已取消';
    notifyListeners();
    unawaited(tts.stop());
    unawaited(ble.send(BandProtocolParser.frameSosOff())); // 不等待云端就停止手环提示
    // 旧请求可能已决定失败/成功但尚未清理 job；等待后补交取消。
    final pending = _sosSyncJobs[rec.event.id];
    if (pending != null) await pending;
    if (!_disposed && _unsyncedSos.contains(rec.event.id)) {
      await retrySosSync(rec.event.id);
    }
  }

  // ———————————————— 内部工具 ————————————————
  void _upsertEvent(MsEvent ev) {
    final i = events.indexWhere((r) => r.event.id == ev.id);
    if (i >= 0) {
      events[i].event = ev;
    }
  }

  void clearMessages() {
    lastError = null;
    lastInfo = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    _hbTimer?.cancel();
    _frameSub?.cancel();
    _bandStateSub?.cancel();
    _demoSub?.cancel();
    _demo.stop();
    ble.dispose();
    api.dispose();
    super.dispose();
  }
}
