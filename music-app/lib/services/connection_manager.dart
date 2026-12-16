import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'api_client.dart';
import 'p2p_connection.dart';
import 'tunnel_client.dart';

enum LinkStatus { idle, connecting, connected, reconnecting, failed }

/// 管理“向云端申请会话 → WebRTC 打洞 → DataChannel 隧道”的完整生命周期，
/// 包含指数退避自动重连、链路模式检测。
class ConnectionManager extends ChangeNotifier {
  ConnectionManager({required this.api});

  final ApiClient api;

  LinkStatus status = LinkStatus.idle;
  LinkMode mode = LinkMode.unknown;
  LinkMode? lastMode;
  String? error;
  String? agentId;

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
      await connection.establish(session: session, wsUrl: wsUrl);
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
      status = LinkStatus.connected;
      error = null;
      _notify();

      final detected = await connection.detectLinkMode();
      if (_disposed || !identical(_connection, connection)) return;
      if (detected != LinkMode.unknown) {
        mode = detected;
        lastMode = detected;
      } else {
        mode = lastMode ?? LinkMode.unknown;
      }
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
    mode = LinkMode.unknown;
    status = LinkStatus.reconnecting;
    error = '与本地代理的连接已断开，正在重连…';
    _notify();
    _scheduleRetry();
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
    super.dispose();
  }
}
