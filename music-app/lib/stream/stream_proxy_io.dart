import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../cache/audio_cache.dart';
import '../cache/audio_cache_io.dart';
import '../services/tunnel_client.dart';
import 'stream_proxy_base.dart';

StreamProxy createStreamProxy({AudioCache? cache}) =>
    IoStreamProxy(cache: cache is IoAudioCache ? cache : null);

/// 原生端流代理：监听 127.0.0.1 随机端口，把 `/stream/{id}` 的 Range 请求
/// 经 DataChannel 隧道转发给本地 music-agent，并将响应流式写回播放器。
/// 已命中本地缓存时直接由本地文件提供，不再走隧道。
class IoStreamProxy implements StreamProxy {
  IoStreamProxy({IoAudioCache? cache}) : _cache = cache;

  final IoAudioCache? _cache;
  HttpServer? _server;
  Future<TunnelClient?> Function()? _tunnelProvider;
  String? _baseUrl;

  @override
  Future<void> start(Future<TunnelClient?> Function() tunnelProvider) async {
    _tunnelProvider = tunnelProvider;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    _baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((request) {
      unawaited(_handle(request));
    }, onError: (Object _) {});
  }

  @override
  String streamUrl(String trackId) {
    final base = _baseUrl;
    if (base == null) {
      throw StateError('流代理尚未启动');
    }
    return '$base/stream/${Uri.encodeComponent(trackId)}';
  }

  @override
  String get baseUrl => _baseUrl ?? '';

  @override
  Future<void> stop() async {
    final server = _server;
    _server = null;
    _baseUrl = null;
    _tunnelProvider = null;
    if (server != null) {
      await server.close(force: true);
    }
  }

  static String _stripExtension(String id) {
    final dot = id.lastIndexOf('.');
    if (dot <= 0 || dot >= id.length - 1) return id;
    final ext = id.substring(dot + 1);
    if (ext.length > 5) return id;
    for (var i = 0; i < ext.length; i++) {
      final c = ext.codeUnitAt(i);
      final isDigit = c >= 0x30 && c <= 0x39;
      final isUpper = c >= 0x41 && c <= 0x5a;
      final isLower = c >= 0x61 && c <= 0x7a;
      if (!isDigit && !isUpper && !isLower) return id;
    }
    return id.substring(0, dot);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }
      final path = request.uri.path;
      if (!path.startsWith('/stream/')) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      // 兼容 /stream/{id}.{ext}（Poweramp 等播放器依赖扩展名识别格式），
      // 内部查缓存与隧道转发仍使用不带扩展名的 /stream/{id}。
      String trackId;
      try {
        trackId = _stripExtension(
          Uri.decodeComponent(path.substring('/stream/'.length)),
        );
      } catch (_) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      if (trackId.isEmpty) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final upstreamPath = '/stream/${Uri.encodeComponent(trackId)}';
      final cache = _cache;
      if (cache != null) {
        try {
          if (await cache.tryServe(request, trackId)) return;
        } catch (_) {
          // 本地缓存路径异常时直接结束本次请求，避免响应被重复写入
          try {
            await response.close();
          } catch (_) {}
          return;
        }
      }
      final provider = _tunnelProvider;
      if (provider == null) {
        response.statusCode = HttpStatus.serviceUnavailable;
        await response.close();
        return;
      }

      TunnelClient? tunnel;
      try {
        tunnel = await provider();
      } catch (_) {
        tunnel = null;
      }
      if (tunnel == null) {
        response.statusCode = HttpStatus.serviceUnavailable;
        response.write('本地代理未连接');
        await response.close();
        return;
      }

      final headers = <String, String>{};
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null && range.isNotEmpty) headers['range'] = range;
      final ifNoneMatch = request.headers.value(HttpHeaders.ifNoneMatchHeader);
      if (ifNoneMatch != null && ifNoneMatch.isNotEmpty) {
        headers['if-none-match'] = ifNoneMatch;
      }
      final ifModifiedSince =
          request.headers.value(HttpHeaders.ifModifiedSinceHeader);
      if (ifModifiedSince != null && ifModifiedSince.isNotEmpty) {
        headers['if-modified-since'] = ifModifiedSince;
      }

      TunnelResponse upstream;
      try {
        upstream = await tunnel.request(
          request.method,
          upstreamPath,
          headers: headers.isEmpty ? null : headers,
        );
      } catch (e) {
        response.statusCode = HttpStatus.badGateway;
        response.write('隧道请求失败: $e');
        await response.close();
        return;
      }

      response.statusCode = upstream.status;

      const passthrough = <String>[
        'content-type',
        'content-range',
        'accept-ranges',
        'etag',
        'last-modified',
        'cache-control',
      ];
      for (final name in passthrough) {
        final value = upstream.headers[name];
        if (value != null && value.isNotEmpty) {
          response.headers.set(name, value);
        }
      }
      final contentLengthRaw = upstream.headers['content-length'];
      if (contentLengthRaw != null &&
          upstream.status != HttpStatus.noContent &&
          upstream.status != HttpStatus.notModified) {
        final length = int.tryParse(contentLengthRaw.trim());
        if (length != null && length >= 0) {
          response.contentLength = length;
        }
      }

      if (request.method == 'HEAD' ||
          upstream.status == HttpStatus.noContent ||
          upstream.status == HttpStatus.notModified) {
        upstream.cancel();
        await response.close();
        return;
      }

      try {
        var pendingBytes = 0;
        await for (final Uint8List chunk in upstream.body) {
          response.add(chunk);
          pendingBytes += chunk.length;
          if (pendingBytes > 128 * 1024) {
            await response.flush();
            pendingBytes = 0;
          }
        }
        await response.close();
      } catch (_) {
        upstream.cancel();
        try {
          await response.close();
        } catch (_) {}
      }
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }
}
