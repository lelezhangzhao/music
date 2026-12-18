import '../services/tunnel_client.dart';

/// 把播放器的 HTTP Range 请求桥接到 P2P DataChannel 隧道的本地流代理。
///
/// - 原生端（Android / iOS / Windows / Linux）：`dart:io` 回环 HttpServer
/// - Web 端：Service Worker 拦截 `/stream/{id}`，经 postMessage 桥接到页面
abstract class StreamProxy {
  Future<void> start(Future<TunnelClient?> Function() tunnelProvider);

  /// 返回播放器可直接访问的曲目 URL。
  String streamUrl(String trackId);

  /// 本地流代理的基地址（如 http://127.0.0.1:端口）；未就绪或 Web 端返回空字符串。
  String get baseUrl;

  /// 注册上游流返回 404 时的回调（曲目 ID 已失效，如曲库重命名后播放列表过期）。
  void setUpstreamNotFoundListener(void Function(String trackId)? listener) {}

  Future<void> stop();
}
