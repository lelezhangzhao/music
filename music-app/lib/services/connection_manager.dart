import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../models/models.dart';
import '../stream/stream_policy.dart';
import 'api_client.dart';
import 'p2p_connection.dart';
import 'p2p_diagnostics.dart';
import 'tunnel_client.dart';

enum LinkStatus { idle, connecting, connected, reconnecting, failed }

/// 管理“向云端申请会话 → WebRTC 打洞 → DataChannel 隧道”的完整生命周期，
/// 包含指数退避自动重连、链路模式检测。
class ConnectionManager extends ChangeNotifier {
  ConnectionManager({required this.api, StreamPolicy? policy}) : _policy = policy;

  final ApiClient api;
  final StreamPolicy? _policy;

  LinkStatus status = LinkStatus.idle;
  LinkMode mode = LinkMode.unknown;
  LinkMode? lastMode;
  String? error;
  String? agentId;

  /// 链路模式变化通知（供 UI / 诊断面板单独监听）。
  final ValueNotifier<LinkMode> linkModeNotifier =
      ValueNotifier<LinkMode>(LinkMode.unknown);

  /// 最近一次采集的选路与流量详情。
  LinkInfo? linkInfo;

  /// Agent 心跳上报的 NAT 诊断结论。
  NatReport? natReport;
  String natType = '';

  /// 最近一次建链与链路检测耗时（毫秒）。
  int? lastConnectMs;
  int? lastDetectMs;

  TunnelClient? _tunnel;
  P2pConnection? _connection;
  Future<void>? _connectingFuture;
  Timer? _retryTimer;
  bool _disposed = false;
  bool _everConnected = false;
  int _attempt = 0;

  TunnelClient? get tunnel => _tunnel;
  bool get isConnected => status == LinkStatus.connected && _tunnel != null;
  bool get isBusy =>
      status == LinkStatus.connecting || status == LinkStatus.reconnecting;

  StreamRoute _routeOf(LinkMode value) {
    switch (value) {
      case LinkMode.direct:
        return StreamRoute.direct;
      case LinkMode.relay:
        return StreamRoute.relay;
      case LinkMode.unknown:
        return StreamRoute.unknown;
    }
  }

  void _applyMode(LinkMode value) {
    mode = value;
    if (value != LinkMode.unknown) lastMode = value;
    if (linkModeNotifier.value != value) linkModeNotifier.value = value;
    _policy?.syncRoute(_routeOf(value));
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> connect() {
    if (_disposed) return Future.value();
    if (isConnected) return Future.value();
    final pending = _connectingFuture;
    if (pending != null) return pending;
    final future = _doConnect();
    _connectingFuture = future;
    future.whenComplete(() {
      if (identical(_connectingFuture, future)) {
        _connectingFuture = null;
      }
    });
    return future;
  }

  /// 供流代理使用：若尚未连接则等待连接建立，失败返回 null。
  Future<TunnelClient?> ensureTunnel() async {
    if (isConnected) return _tunnel;
    await connect();
    return isConnected ? _tunnel : null;
  }

  /// 探测隧道是否仍然可用（回到前台/开始播放前调用）。
  ///
  /// 已连接时发送一个轻量请求确认链路真的通；若超时或失败则视为断链并立即
  /// 重建，避免请求卡到上游超时。未连接时立即重连（重置退避等待）。
  Future<bool> checkAlive({Duration timeout = const Duration(seconds: 2)}) async {
    if (_disposed) return false;
    if (!isConnected) {
      unawaited(reconnectNow());
      return false;
    }
    final tunnel = _tunnel;
    if (tunnel == null || tunnel.isClosed) {
      final connection = _connection;
      if (connection != null) _handleConnectionLost(connection);
      return false;
    }
    try {
      final resp = await tunnel
          .request('GET', '/transcode/status')
          .timeout(timeout);
      resp.cancel();
      return true;
    } catch (_) {
      if (_disposed) return false;
      final connection = _connection;
      if (connection != null) _handleConnectionLost(connection);
      return false;
    }
  }

  Future<void> _doConnect() async {
    if (_disposed) return;
    _retryTimer?.cancel();
    _retryTimer = null;

    status = _everConnected ? LinkStatus.reconnecting : LinkStatus.connecting;
    error = null;
    _notify();

    try {
      final session = await api.createSession();
      if (_disposed) return;
      agentId = session.agentId;
      final wsUrl = api.resolveWsUrl(session.signalPath);

      final connection = P2pConnection();
      connection.onLost = () => _handleConnectionLost(connection);
      final connectWatch = Stopwatch()..start();
      await connection.establish(session: session, wsUrl: wsUrl);
      connectWatch.stop();
      lastConnectMs = connectWatch.elapsedMilliseconds;
      if (_disposed) {
        await connection.close();
        return;
      }

      final tunnel = TunnelClient();
      tunnel.attach(connection.dataChannel!);

      _connection = connection;
      _tunnel = tunnel;
      _everConnected = true;
      _attempt = 0;
      linkInfo = null;
      status = LinkStatus.connected;
      error = null;
      _notify();

      final detectWatch = Stopwatch()..start();
      LinkInfo? info = await connection.inspectLink();
      LinkMode detected = LinkMode.unknown;
      if (info != null && info.hasPair) {
        linkInfo = info;
        detected = info.isRelay ? LinkMode.relay : LinkMode.direct;
      } else {
        detected = await connection.detectLinkMode();
        if (detected != LinkMode.unknown) {
          info = await connection.inspectLink();
          if (info != null) linkInfo = info;
        }
      }
      detectWatch.stop();
      lastDetectMs = detectWatch.elapsedMilliseconds;
      if (_disposed || !identical(_connection, connection)) return;
      _applyMode(
        detected != LinkMode.unknown
            ? detected
            : (lastMode ?? LinkMode.unknown),
      );
      if (mode == LinkMode.relay) unawaited(refreshAgentNat());
      _notify();
    } catch (e) {
      if (_disposed) return;
      error = _friendlyError(e);
      status = LinkStatus.failed;
      _notify();
      _scheduleRetry();
    }
  }

  void _handleConnectionLost(P2pConnection connection) {
    if (_disposed || !identical(_connection, connection)) return;
    _connection = null;
    _tunnel?.close();
    _tunnel = null;
    linkInfo = null;
    _applyMode(LinkMode.unknown);
    status = LinkStatus.reconnecting;
    error = '与本地代理的连接已断开，正在重连…';
    _notify();
    _scheduleRetry();
  }

  /// 重新采集当前连接的选路与流量诊断信息（诊断面板打开/刷新时调用）。
  Future<void> refreshDiagnostics() async {
    final connection = _connection;
    if (_disposed || connection == null) return;
    final watch = Stopwatch()..start();
    final info = await connection.inspectLink();
    watch.stop();
    if (_disposed || !identical(_connection, connection)) return;
    lastDetectMs = watch.elapsedMilliseconds;
    if (info != null) linkInfo = info;
    if (info != null && info.hasPair) {
      _applyMode(info.isRelay ? LinkMode.relay : LinkMode.direct);
    }
    _notify();
  }

  /// 更新 Agent 上报的 NAT 类型结论。
  void setNatType(String raw) {
    natType = raw.trim();
    natReport = NatReport.fromAgentNatType(natType);
    _notify();
  }

  /// 向服务器查询当前 Agent 心跳上报的 NAT 类型（失败静默）。
  Future<void> refreshAgentNat() async {
    if (_disposed) return;
    try {
      final agents = await api.agents();
      if (_disposed) return;
      AgentStatus? match;
      final currentId = agentId;
      if (currentId != null && currentId.isNotEmpty) {
        for (final agent in agents) {
          if (agent.agentId == currentId) {
            match = agent;
            break;
          }
        }
      }
      match ??= agents.isEmpty ? null : agents.first;
      if (match == null) return;
      if ((agentId == null || agentId!.isEmpty) && match.agentId.isNotEmpty) {
        agentId = match.agentId;
      }
      setNatType(match.natType);
    } catch (_) {}
  }

  void _scheduleRetry() {
    if (_disposed) return;
    _retryTimer?.cancel();
    final exponent = math.min(_attempt, 4);
    final delay = Duration(milliseconds: 1000 * (1 << exponent));
    _attempt++;
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (_disposed) return;
      // 连接仍有效则跳过
      if (isConnected) return;
      connect();
    });
  }

  /// 用户主动触发立即重连（重置退避）。
  Future<void> reconnectNow() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _attempt = 0;
    if (isConnected) return Future.value();
    return connect();
  }

  String _friendlyError(Object e) {
    if (e is ApiException) {
      switch (e.code) {
        case 'agent_offline':
          return '本地代理不在线，请确认 music-agent 已启动';
        case 'agent_unknown':
          return '未知的本地代理';
        case 'unauthorized':
          return '登录已失效，请重新登录';
        default:
          return e.message;
      }
    }
    if (e is P2pException) return e.message;
    if (e is TimeoutException) return '连接超时，请检查网络或信令服务器';
    return '连接失败: $e';
  }

  @override
  void dispose() {
    _disposed = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    final tunnel = _tunnel;
    _tunnel = null;
    tunnel?.close();
    final connection = _connection;
    _connection = null;
    connection?.onLost = null;
    connection?.close().catchError((Object _) {});
    _policy?.syncRoute(StreamRoute.unknown);
    linkModeNotifier.dispose();
    super.dispose();
  }
}
