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

/// 无 dart:io 的平台（Web）不支持 TCP 探测。
Future<TcpProbeResult> probeTcp(
  String host,
  int port, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  return TcpProbeResult(
    host: host,
    port: port,
    ok: false,
    elapsedMs: 0,
    error: '当前平台不支持 TCP 探测',
  );
}
