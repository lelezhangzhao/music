import 'dart:async';
import 'dart:typed_data';

import '../services/tunnel_client.dart';

/// 一次歌词 HTTP 响应（状态码、响应头、响应体）。
class LyricsHttpResponse {
  const LyricsHttpResponse({
    required this.status,
    this.headers = const <String, String>{},
    this.body = const <int>[],
  });

  final int status;
  final Map<String, String> headers;
  final List<int> body;
}

/// 歌词仓库依赖的 HTTP 传输抽象，便于测试注入。
abstract class LyricsTransport {
  Future<LyricsHttpResponse> send(
    String method,
    String path, {
    Map<String, String>? headers,
    List<int>? body,
  });
}

/// 通过 WebRTC DataChannel 隧道请求本地 agent 的 `/lyrics/` 接口。
class TunnelLyricsTransport implements LyricsTransport {
  TunnelLyricsTransport(
    this._tunnelProvider, {
    this.timeout = const Duration(seconds: 35),
  });

  final Future<TunnelClient?> Function() _tunnelProvider;
  final Duration timeout;

  @override
  Future<LyricsHttpResponse> send(
    String method,
    String path, {
    Map<String, String>? headers,
    List<int>? body,
  }) async {
    final client = await _tunnelProvider().timeout(timeout);
    if (client == null) {
      throw TunnelException('本地代理未连接');
    }
    final response = await client
        .request(
          method,
          path,
          headers: headers,
          body: body == null ? null : Uint8List.fromList(body),
        )
        .timeout(timeout);
    final builder = BytesBuilder(copy: false);
    try {
      await response.body.forEach(builder.add).timeout(timeout);
    } catch (_) {
      response.cancel();
      rethrow;
    }
    return LyricsHttpResponse(
      status: response.status,
      headers: response.headers,
      body: builder.takeBytes(),
    );
  }
}
