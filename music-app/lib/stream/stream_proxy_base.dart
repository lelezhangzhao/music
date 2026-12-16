import '../services/tunnel_client.dart';

/// 把播放器的 HTTP Range 请求桥接到 P2P DataChannel 隧道的本地流代理。
///
/// - 原生端（Android / iOS / Windows / Linux）：`dart:io` 回环 HttpServer
/// - Web 端：Service Worker 拦截 `/stream/{id}`，经 postMessage 桥接到页面
abstract class StreamProxy {
  Future<void> start(Future<TunnelClient?> Function() tunnelProvider);

  /// 返回播放器可直接访问的曲目 URL。
  String streamUrl(String trackId);

  Future<void> stop();
}
