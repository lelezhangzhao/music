import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/transcode_client.dart';
import 'package:music_app/services/tunnel_client.dart';

void main() {
  const track = Track(
    id: 't1',
    title: '重曲',
    artist: '歌手',
    ext: 'flac',
    size: 30000000,
    duration: 240,
  );

  test('prepare：返回 ready 并发送正确的请求体', () async {
    final tunnel = _MockTunnel([
      _MockResp(
        200,
        jsonEncode(<String, dynamic>{
          'state': 'ready',
          'profile': 'low',
          'size': 4123456,
          'ext': 'mp3',
          'content_type': 'audio/mpeg',
          'bitrate_kbps': 128,
          'cached': true,
        }),
      ),
    ]);
    final client = TranscodeClient(() async => tunnel);
    final result = await client.prepare(track);
    expect(result.ready, isTrue);
    expect(result.state, TranscodePrepareResult.stateReady);
    expect(result.profile, 'low');
    expect(result.size, 4123456);
    expect(result.ext, 'mp3');
    expect(result.contentType, 'audio/mpeg');
    expect(result.bitrateKbps, 128);
    expect(result.cached, isTrue);
    expect(tunnel.methods, ['POST']);
    expect(tunnel.paths, ['/transcode/prepare']);
    expect(tunnel.headers.first?['content-type'], 'application/json');
    final payload =
        jsonDecode(tunnel.bodies.first) as Map<String, dynamic>;
    expect(payload['id'], 't1');
    expect(payload['profile'], 'low');
    expect(payload['wait'], isTrue);
    expect(payload['timeout_ms'], 8000);
    expect(client.unsupported, isFalse);
  });

  test('prepare：pending 不标记 unsupported', () async {
    final tunnel = _MockTunnel([
      _MockResp(
        200,
        jsonEncode(<String, dynamic>{'state': 'pending', 'profile': 'low'}),
      ),
    ]);
    final client = TranscodeClient(() async => tunnel);
    final result = await client.prepare(track, timeout: const Duration(seconds: 15));
    expect(result.pending, isTrue);
    expect(result.unsupported, isFalse);
    expect(client.unsupported, isFalse);
    expect(tunnel.bodies.length, 1);
    final payload =
        jsonDecode(tunnel.bodies.first) as Map<String, dynamic>;
    expect(payload['timeout_ms'], 15000);
    expect(payload['profile'], 'low');
  });

  test('prepare：404 标记 unsupported 并短路后续调用', () async {
    final tunnel = _MockTunnel([_MockResp(404, '')]);
    final client = TranscodeClient(() async => tunnel);
    final first = await client.prepare(track);
    expect(first.unsupported, isTrue);
    expect(client.unsupported, isTrue);

    final second = await client.prepare(track);
    expect(second.unsupported, isTrue);
    final status = await client.refreshStatus();
    expect(status, isNull);
    // 只发过一次请求，确认短路生效
    expect(tunnel.paths.length, 1);
  });

  test('prepare：响应 state=unsupported 也短路后续调用', () async {
    final tunnel = _MockTunnel([
      _MockResp(200, jsonEncode(<String, dynamic>{'state': 'unsupported'})),
    ]);
    final client = TranscodeClient(() async => tunnel);
    final first = await client.prepare(track);
    expect(first.unsupported, isTrue);
    expect(client.unsupported, isTrue);
    final again = await client.refreshStatus();
    expect(again, isNull);
    expect(tunnel.paths.length, 1);
  });

  test('prepare：非 200 返回 failed 但不标记 unsupported', () async {
    final tunnel = _MockTunnel([_MockResp(500, '')]);
    final client = TranscodeClient(() async => tunnel);
    final result = await client.prepare(track);
    expect(result.state, TranscodePrepareResult.stateFailed);
    expect(result.error, 'HTTP 500');
    expect(client.unsupported, isFalse);
  });

  test('prepare：隧道未连接返回 failed', () async {
    final client = TranscodeClient(() async => null);
    final result = await client.prepare(track);
    expect(result.state, TranscodePrepareResult.stateFailed);
    expect(result.error, '本地代理未连接');
  });

  test('refreshStatus：解析状态与档位', () async {
    final tunnel = _MockTunnel([
      _MockResp(
        200,
        jsonEncode(<String, dynamic>{
          'enabled': true,
          'available': true,
          'cached_bytes': 123456,
          'cached_count': 3,
          'max_bytes': 999999,
          'inflight': 1,
          'profiles': [
            <String, dynamic>{
              'name': 'low',
              'ext': 'mp3',
              'content_type': 'audio/mpeg',
              'bitrate_kbps': 128,
            },
          ],
        }),
      ),
    ]);
    final client = TranscodeClient(() async => tunnel);
    final status = await client.refreshStatus();
    expect(status, isNotNull);
    expect(status!.enabled, isTrue);
    expect(status.available, isTrue);
    expect(status.cachedBytes, 123456);
    expect(status.cachedCount, 3);
    expect(status.maxBytes, 999999);
    expect(status.inflight, 1);
    expect(status.profiles.length, 1);
    expect(status.profiles.first.name, 'low');
    expect(status.profiles.first.ext, 'mp3');
    expect(status.profiles.first.contentType, 'audio/mpeg');
    expect(status.profiles.first.bitrateKbps, 128);
    expect(tunnel.methods, ['GET']);
    expect(tunnel.paths, ['/transcode/status']);
  });

  test('refreshStatus：405 标记 unsupported 并返回 null', () async {
    final tunnel = _MockTunnel([_MockResp(405, '')]);
    final client = TranscodeClient(() async => tunnel);
    expect(await client.refreshStatus(), isNull);
    expect(client.unsupported, isTrue);
    expect(await client.refreshStatus(), isNull);
    expect(tunnel.paths.length, 1);
  });

  test('refreshStatus：隧道为空返回 null', () async {
    final client = TranscodeClient(() async => null);
    expect(await client.refreshStatus(), isNull);
  });

  test('TranscodePrepareResult.fromJson 缺省字段容错', () {
    final empty = TranscodePrepareResult.fromJson(<String, dynamic>{});
    expect(empty.state, isEmpty);
    expect(empty.size, 0);
    expect(empty.bitrateKbps, 0);
    expect(empty.cached, isFalse);
    expect(empty.ready, isFalse);

    final ready = TranscodePrepareResult.fromJson(<String, dynamic>{
      'state': 'ready',
      'size': 100,
      'bitrate_kbps': 128,
      'cached': true,
    });
    expect(ready.ready, isTrue);
    expect(ready.cached, isTrue);
    expect(ready.size, 100);
  });
}

class _MockResp {
  const _MockResp(this.status, this.body);

  final int status;
  final String body;
}

/// 按队列返回响应的假隧道；记录每次请求以便断言。
class _MockTunnel extends TunnelClient {
  _MockTunnel(this.responses);

  final List<_MockResp> responses;
  final List<String> methods = <String>[];
  final List<String> paths = <String>[];
  final List<String> bodies = <String>[];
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
    bodies.add(body == null ? '' : utf8.decode(body));
    this.headers.add(headers);
    final spec = responses.removeAt(0);
    final state = TunnelStreamState(_nextId++);
    final response = TunnelResponse(
      streamId: state.id,
      status: spec.status,
      headers: const <String, String>{},
      client: this,
      state: state,
    );
    state.head.complete(response);
    unawaited(() async {
      if (spec.body.isNotEmpty && !state.controller.isClosed) {
        state.controller.add(Uint8List.fromList(utf8.encode(spec.body)));
      }
      if (!state.controller.isClosed) await state.controller.close();
    }());
    return response;
  }
}
