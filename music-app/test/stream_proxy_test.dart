import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/cache/audio_cache_io.dart';
import 'package:music_app/services/tunnel_client.dart';
import 'package:music_app/stream/stream_policy.dart';
import 'package:music_app/stream/stream_proxy.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('流代理：relay 下透传质量头与变体响应头，支持 .low 后缀与扩展名剥离', () async {
    final policy = StreamPolicy(
      route: StreamRoute.relay,
      transcodeSupported: true,
    );
    final proxy = createStreamProxy(policy: policy);
    final tunnel = _RecordingTunnel(
      responseHeaders: const <String, String>{
        'x-stream-variant': 'low',
        'x-stream-bitrate': '128000',
      },
    );
    await proxy.start(() async => tunnel);
    addTearDown(proxy.stop);

    final r = await _get(
      proxy.baseUrl,
      '/stream/abc?quality=low',
      headers: const <String, String>{'range': 'bytes=4-7'},
    );
    expect(r.status, 206);
    expect(r.headers['x-stream-variant'], 'low');
    expect(r.headers['x-stream-bitrate'], '128000');
    expect(r.bytes, <int>[1, 2, 3, 4]);
    expect(tunnel.paths, <String>['/stream/abc']);
    expect(tunnel.headers.first?['x-stream-quality'], 'low');
    expect(tunnel.headers.first?['x-stream-mode'], 'relay');
    expect(tunnel.headers.first?['range'], 'bytes=4-7');

    // 默认 auto（由 Agent 按链路决定）
    await _get(proxy.baseUrl, '/stream/abc');
    expect(tunnel.headers.last?['x-stream-quality'], 'auto');
    expect(tunnel.headers.last?['x-stream-mode'], 'relay');

    // .low.mp3 后缀强制 low 且剥离扩展名
    await _get(proxy.baseUrl, '/stream/abc.low.mp3');
    expect(tunnel.paths.last, '/stream/abc');
    expect(tunnel.headers.last?['x-stream-quality'], 'low');

    // 普通 .mp3 扩展名剥离，仍走 auto
    await _get(proxy.baseUrl, '/stream/abc.mp3');
    expect(tunnel.paths.last, '/stream/abc');
    expect(tunnel.headers.last?['x-stream-quality'], 'auto');
  });

  test('流代理：转码未确认时 low 请求降级为 auto，直连透传 direct', () async {
    final policy = StreamPolicy(
      route: StreamRoute.direct,
      transcodeSupported: false,
    );
    final proxy = createStreamProxy(policy: policy);
    final tunnel = _RecordingTunnel();
    await proxy.start(() async => tunnel);
    addTearDown(proxy.stop);

    await _get(proxy.baseUrl, '/stream/t1?quality=low');
    expect(tunnel.headers.last?['x-stream-quality'], 'auto');
    expect(tunnel.headers.last?['x-stream-mode'], 'direct');
  });

  test('流代理：中继下 low 变体缓存优先命中且不访问隧道', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('stream_proxy_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    final data = List<int>.generate(5000, (i) => i & 0xff);
    await File('${filesDir.path}/歌手 - 歌 (128K).mp3').writeAsBytes(data);
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(<String, dynamic>{
      'version': 2,
      'entries': {
        'abc@low128': {
          'file': '歌手 - 歌 (128K).mp3',
          'size': data.length,
          'ext': 'mp3',
          'created_at': 1,
          'title': '歌',
          'artist': '歌手',
          'variant': 'low128',
        },
      },
      'stats': <String, dynamic>{},
    }));
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final policy = StreamPolicy(
      route: StreamRoute.relay,
      transcodeSupported: true,
    );
    final proxy = createStreamProxy(cache: cache, policy: policy);
    final tunnel = _RecordingTunnel();
    await proxy.start(() async => tunnel);
    addTearDown(() async {
      await proxy.stop();
      cache.dispose();
    });

    final r = await _get(
      proxy.baseUrl,
      '/stream/abc?quality=low',
      headers: const <String, String>{'range': 'bytes=0-99'},
    );
    expect(r.status, 206);
    expect(r.headers['x-stream-variant'], 'low');
    expect(r.headers['content-type'], 'audio/mpeg');
    expect(r.headers['content-range'], 'bytes 0-99/${data.length}');
    expect(r.bytes.length, 100);
    expect(r.bytes.first, data.first);
    expect(tunnel.paths, isEmpty);
  });

  test('流代理：高低双缓存共存时按请求档位命中（low 优先低，其它优先高）',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('stream_proxy_both_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    final origData = List<int>.generate(8000, (i) => (i + 1) & 0xff);
    final lowData = List<int>.generate(5000, (i) => (i + 7) & 0xff);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await File('${filesDir.path}/歌手 - 歌.flac').writeAsBytes(origData);
    await File('${filesDir.path}/歌手 - 歌 (128K).mp3').writeAsBytes(lowData);
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(<String, dynamic>{
      'version': 3,
      'entries': {
        'abc': {
          'file': '歌手 - 歌.flac',
          'size': origData.length,
          'ext': 'flac',
          'created_at': 1,
          'title': '歌',
          'artist': '歌手',
          'variant': 'orig',
          'last_used_at': nowMs,
        },
        'abc@low128': {
          'file': '歌手 - 歌 (128K).mp3',
          'size': lowData.length,
          'ext': 'mp3',
          'created_at': 1,
          'title': '歌',
          'artist': '歌手',
          'variant': 'low128',
          'last_used_at': nowMs,
        },
      },
      'stats': <String, dynamic>{},
    }));
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final policy = StreamPolicy(
      route: StreamRoute.relay,
      transcodeSupported: true,
    );
    final proxy = createStreamProxy(cache: cache, policy: policy);
    final tunnel = _RecordingTunnel();
    await proxy.start(() async => tunnel);
    addTearDown(() async {
      await proxy.stop();
      cache.dispose();
    });

    // 默认 auto：优先命中高码率原文件
    final auto = await _get(
      proxy.baseUrl,
      '/stream/abc',
      headers: const <String, String>{'range': 'bytes=0-99'},
    );
    expect(auto.status, 206);
    expect(auto.headers['x-stream-variant'], 'orig');
    expect(auto.headers['content-type'], 'audio/flac');
    expect(auto.bytes.length, 100);
    expect(auto.bytes.first, origData.first);

    // 显式 low：优先命中 128K 副本
    final low = await _get(
      proxy.baseUrl,
      '/stream/abc?quality=low',
      headers: const <String, String>{'range': 'bytes=0-99'},
    );
    expect(low.status, 206);
    expect(low.headers['x-stream-variant'], 'low');
    expect(low.headers['content-type'], 'audio/mpeg');
    expect(low.bytes.first, lowData.first);

    // 显式 orig：优先命中高码率原文件
    final orig = await _get(
      proxy.baseUrl,
      '/stream/abc.flac?quality=orig',
      headers: const <String, String>{'range': 'bytes=0-99'},
    );
    expect(orig.status, 206);
    expect(orig.headers['x-stream-variant'], 'orig');
    expect(orig.bytes.first, origData.first);

    expect(tunnel.paths, isEmpty);
  });
}

class _Result {
  _Result(this.status, this.headers, this.bytes);

  final int status;
  final Map<String, String> headers;
  final List<int> bytes;
}

Future<_Result> _get(
  String baseUrl,
  String path, {
  Map<String, String>? headers,
}) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(Uri.parse('$baseUrl$path'));
    headers?.forEach(req.headers.set);
    final resp = await req.close();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      builder.add(chunk);
    }
    final out = <String, String>{};
    resp.headers.forEach((name, values) {
      out[name.toLowerCase()] = values.join(',');
    });
    return _Result(resp.statusCode, out, builder.takeBytes());
  } finally {
    client.close(force: true);
  }
}

class _RecordingTunnel extends TunnelClient {
  _RecordingTunnel({this.responseHeaders = const <String, String>{}});

  static const List<int> _body = <int>[1, 2, 3, 4];
  final Map<String, String> responseHeaders;
  final List<String> methods = <String>[];
  final List<String> paths = <String>[];
  final List<Map<String, String>?> headers = <Map<String, String>?>[];
  int _nextId = 1;

  @override
  bool get isClosed => false;

  @override
  Future<TunnelResponse> request(
    String method,
    String path, {
    Map<String, String>? headers,
    Uint8List? body,
  }) async {
    methods.add(method);
    paths.add(path);
    this.headers.add(headers);
    final state = TunnelStreamState(_nextId++);
    final response = TunnelResponse(
      streamId: state.id,
      status: 206,
      headers: <String, String>{
        'content-type': 'audio/mpeg',
        'content-length': '${_body.length}',
        ...responseHeaders,
      },
      client: this,
      state: state,
    );
    state.head.complete(response);
    unawaited(() async {
      if (!state.controller.isClosed) {
        state.controller.add(Uint8List.fromList(_body));
        await state.controller.close();
      }
    }());
    return response;
  }
}
