import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../cache/audio_cache.dart';
import '../cache/audio_cache_io.dart';
import '../services/transcode_client.dart';
import '../services/tunnel_client.dart';
import 'stream_policy.dart';
import 'stream_proxy_base.dart';

StreamProxy createStreamProxy({
  AudioCache? cache,
  StreamPolicy? policy,
  TranscodeClient? transcode,
}) =>
    IoStreamProxy(
      cache: cache is IoAudioCache ? cache : null,
      policy: policy,
      transcode: transcode,
    );

/// 原生端流代理：监听 127.0.0.1（优先固定端口区间，被占用时回退随机端口），
/// 把 `/stream/{id}` 的 Range 请求经 DataChannel 隧道转发给本地 music-agent，
/// 并将响应流式写回播放器。已命中本地缓存时直接由本地文件提供，不再走隧道。
class IoStreamProxy implements StreamProxy {
  IoStreamProxy({
    IoAudioCache? cache,
    StreamPolicy? policy,
    TranscodeClient? transcode,
  })  : _cache = cache,
        _policy = policy,
        _transcode = transcode;

  /// 固定端口区间：让导出的 Poweramp 播放列表在 App 重启后地址仍然有效，
  /// 无需等待重新导出即可继续播放。全部被占用时回退为系统分配随机端口。
  static const List<int> _preferredPorts = <int>[
    43871,
    43872,
    43873,
    43874,
    43875,
    43876,
    43877,
    43878,
    43879,
    43880,
  ];
  static const Duration _providerTimeout = Duration(seconds: 10);
  static const Duration _upstreamRequestTimeout = Duration(seconds: 20);

  final IoAudioCache? _cache;
  final StreamPolicy? _policy;
  final TranscodeClient? _transcode;
  HttpServer? _server;
  Future<TunnelClient?> Function()? _tunnelProvider;
  String? _baseUrl;
  void Function(String trackId)? _onUpstreamNotFound;

  @override
  Future<void> start(Future<TunnelClient?> Function() tunnelProvider) async {
    _tunnelProvider = tunnelProvider;
    HttpServer? server;
    for (final port in _preferredPorts) {
      try {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
        break;
      } on SocketException {
        server = null;
      }
    }
    server ??= await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    _baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((request) {
      unawaited(_handle(request));
    }, onError: (Object _) {});
  }

  @override
  String streamUrl(String trackId, {String? quality}) {
    final base = _baseUrl;
    if (base == null) {
      throw StateError('流代理尚未启动');
    }
    final encoded = Uri.encodeComponent(trackId);
    if (quality == 'low' || quality == 'orig') {
      return '$base/stream/$encoded?quality=$quality';
    }
    return '$base/stream/$encoded';
  }

  @override
  String lowStreamUrl(String trackId) => streamUrl(trackId, quality: 'low');

  @override
  String get baseUrl => _baseUrl ?? '';

  @override
  void setUpstreamNotFoundListener(void Function(String trackId)? listener) {
    _onUpstreamNotFound = listener;
  }

  @override
  Future<void> stop() async {
    final server = _server;
    _server = null;
    _baseUrl = null;
    _tunnelProvider = null;
    _onUpstreamNotFound = null;
    if (server != null) {
      await server.close(force: true);
    }
  }

  static String? _normalizeQuality(String? raw) {
    final value = (raw ?? '').trim().toLowerCase();
    if (value == 'low' || value == 'orig' || value == 'auto') return value;
    return null;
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
      // 兼容 /stream/{id}.{ext}（Poweramp 等播放器依赖扩展名识别格式）与
      // /stream/{id}.low.{ext}（省流变体），内部查缓存与隧道转发仍使用
      // 不带扩展名与后缀的 /stream/{id}。
      String rawId;
      try {
        rawId = Uri.decodeComponent(path.substring('/stream/'.length));
      } catch (_) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      var explicitQuality =
          _normalizeQuality(request.uri.queryParameters['quality']);
      String trackId;
      final lowMatch =
          RegExp(r'^(.*)\.low(?:\.[A-Za-z0-9]{1,5})?$').firstMatch(rawId);
      if (lowMatch != null) {
        trackId = lowMatch.group(1) ?? '';
        explicitQuality ??= 'low';
      } else {
        trackId = _stripExtension(rawId);
      }
      if (trackId.isEmpty) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final upstreamPath = '/stream/${Uri.encodeComponent(trackId)}';
      final policy = _policy;
      var resolvedQuality = explicitQuality ??
          (policy == null ? null : (policy.forceLow ? 'low' : 'auto'));
      if (resolvedQuality == 'low') {
        final supported = policy == null ? true : policy.transcodeSupported;
        final unsupported = _transcode?.unsupported ?? false;
        if (!supported || unsupported) resolvedQuality = 'auto';
      }
      var modeHeader = '';
      if (policy != null) {
        switch (policy.route) {
          case StreamRoute.relay:
            modeHeader = 'relay';
            break;
          case StreamRoute.direct:
            modeHeader = 'direct';
            break;
          case StreamRoute.unknown:
            modeHeader = '';
            break;
        }
      }
      final cache = _cache;
      if (cache != null) {
        // 显式 low（含中继省流起播）优先命中低码率副本并回退原文件；
        // 其它请求（含 auto/orig）优先命中高码率原文件，缺失时再回退 128K。
        final lowFirst = explicitQuality == 'low';
        final variants = lowFirst
            ? const <String>[cacheVariantLow128, cacheVariantOrig]
            : const <String>[cacheVariantOrig, cacheVariantLow128];
        try {
          for (final variant in variants) {
            if (await cache.tryServeVariant(request, trackId, variant)) return;
          }
        } catch (_) {
          // 本地缓存路径异常时直接结束本次请求，避免响应被重复写入
          try {
            response.statusCode = HttpStatus.internalServerError;
          } catch (_) {}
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
        tunnel = await provider().timeout(_providerTimeout);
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
      if (modeHeader.isNotEmpty) headers['x-stream-mode'] = modeHeader;
      if (resolvedQuality != null && resolvedQuality.isNotEmpty) {
        headers['x-stream-quality'] = resolvedQuality;
      }

      TunnelResponse upstream;
      try {
        upstream = await tunnel
            .request(
              request.method,
              upstreamPath,
              headers: headers.isEmpty ? null : headers,
            )
            .timeout(_upstreamRequestTimeout);
      } catch (e) {
        response.statusCode = HttpStatus.badGateway;
        response.write('隧道请求失败: $e');
        await response.close();
        return;
      }

      response.statusCode = upstream.status;
      // 上游返回 404 通常意味着播放列表里的曲目 ID 已过期（曲库重命名/重建），
      // 通知上层触发播放列表刷新以便尽快恢复播放。
      if (upstream.status == HttpStatus.notFound) {
        final listener = _onUpstreamNotFound;
        if (listener != null) {
          try {
            listener(trackId);
          } catch (_) {}
        }
      }

      const passthrough = <String>[
        'content-type',
        'content-range',
        'accept-ranges',
        'etag',
        'last-modified',
        'cache-control',
        'x-stream-variant',
        'x-stream-bitrate',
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
        // 未知长度（分块传输，例如 Agent 边转码边传输）时逐块刷新，
        // 让播放器尽早拿到首批数据，不等缓冲区攒满。
        final streaming = response.contentLength < 0;
        await for (final Uint8List chunk in upstream.body) {
          response.add(chunk);
          if (streaming) {
            await response.flush();
            continue;
          }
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
        response.statusCode = HttpStatus.internalServerError;
      } catch (_) {}
      try {
        await response.close();
      } catch (_) {}
    }
  }
}
