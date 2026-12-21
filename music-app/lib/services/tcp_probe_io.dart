import 'dart:async';
import 'dart:io';

/// 一次 TCP 连通性探测结果（诊断面板用）。
class TcpProbeResult {
  const TcpProbeResult({
    required this.host,
    required this.port,
    required this.ok,
    required this.elapsedMs,
    this.error = '',
  });

  final String host;
  final int port;
  final bool ok;
  final int elapsedMs;
  final String error;

  String get label {
    if (ok) return '可连通（${elapsedMs}ms）';
    return error.isEmpty ? '不可达' : '不可达：$error';
  }

  String get endpoint => '$host:$port';
}

/// 尝试与 [host]:[port] 建立 TCP 连接，用于排查信令服务器可达性。
Future<TcpProbeResult> probeTcp(
  String host,
  int port, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final sw = Stopwatch()..start();
  try {
    final socket = await Socket.connect(host, port, timeout: timeout);
    sw.stop();
    socket.destroy();
    return TcpProbeResult(
      host: host,
      port: port,
      ok: true,
      elapsedMs: sw.elapsedMilliseconds,
    );
  } catch (e) {
    sw.stop();
    return TcpProbeResult(
      host: host,
      port: port,
      ok: false,
      elapsedMs: sw.elapsedMilliseconds,
      error: _shortError(e),
    );
  }
}

String _shortError(Object e) {
  final text = e.toString();
  return text.length > 80 ? '${text.substring(0, 80)}…' : text;
}
