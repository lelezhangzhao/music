import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/lyrics/lrc.dart';
import 'package:music_app/lyrics/lyrics_cache_base.dart';
import 'package:music_app/lyrics/lyrics_cache_io.dart';
import 'package:music_app/lyrics/lyrics_repository.dart';
import 'package:music_app/models/models.dart';

class _FakeStore implements LyricsCacheStore {
  final Map<String, Map<String, dynamic>> data = {};

  @override
  Future<Map<String, dynamic>?> read(String trackId) async {
    final value = data[trackId];
    return value == null ? null : Map<String, dynamic>.from(value);
  }

  @override
  Future<void> write(String trackId, Map<String, dynamic> data) async {
    this.data[trackId] = Map<String, dynamic>.from(data);
  }

  @override
  Future<void> delete(String trackId) async {
    data.remove(trackId);
  }
}

class _Request {
  _Request(this.method, this.path, this.headers, this.body);

  final String method;
  final String path;
  final Map<String, String>? headers;
  final List<int>? body;
}

class _FakeTransport implements LyricsTransport {
  _FakeTransport(this.handler);

  final Future<LyricsHttpResponse> Function(_Request request) handler;
  final List<_Request> requests = <_Request>[];

  @override
  Future<LyricsHttpResponse> send(
    String method,
    String path, {
    Map<String, String>? headers,
    List<int>? body,
  }) {
    final request = _Request(method, path, headers, body);
    requests.add(request);
    return handler(request);
  }
}

LyricsHttpResponse _jsonResponse(
  int status,
  Object body, {
  Map<String, String> headers = const <String, String>{},
}) {
  return LyricsHttpResponse(
    status: status,
    headers: headers,
    body: utf8.encode(jsonEncode(body)),
  );
}

const Track _track = Track(
  id: 'abc123',
  title: '晴天',
  artist: '周杰伦',
  ext: 'flac',
  duration: 269.0,
);

Map<String, dynamic> _okRecord({
  String id = 'abc123',
  String etag = '"abc123-1"',
  String source = 'lrclib',
  bool synced = true,
}) {
  return <String, dynamic>{
    'track_id': id,
    'status': 'ok',
    'source': source,
    'synced': synced,
    'lines': [
      {'time_ms': 10000, 'text': '故事的小黄花'},
      {'time_ms': 15500, 'text': '从出生那年就飘着'},
    ],
    'version': 1,
    'etag': etag,
  };
}

void main() {
  test('LyricsDocument indexAt and lineAt', () {
    final doc = LyricsDocument(
      synced: true,
      lines: const [
        LyricLine(time: Duration(milliseconds: 500), text: '第一句'),
        LyricLine(time: Duration(seconds: 5), text: '第二句'),
        LyricLine(time: Duration(seconds: 10), text: '第三句'),
      ],
    );
    expect(doc.indexAt(Duration.zero), -1);
    expect(doc.indexAt(const Duration(milliseconds: 500)), 0);
    expect(doc.indexAt(const Duration(milliseconds: 4999)), 0);
    expect(doc.indexAt(const Duration(seconds: 5)), 1);
    expect(doc.indexAt(const Duration(seconds: 20)), 2);
    expect(doc.lineAt(const Duration(seconds: 10))?.text, '第三句');
    expect(doc.lineAt(Duration.zero), isNull);
    const plain = LyricsDocument(
      synced: false,
      lines: [LyricLine(time: Duration.zero, text: '纯文本')],
    );
    expect(plain.indexAt(const Duration(seconds: 3)), -1);
    expect(plain.lineAt(const Duration(seconds: 3)), isNull);
  });

  test('LyricsRepository fetches from agent once then serves memory', () async {
    final transport = _FakeTransport((request) async {
      expect(request.method, 'GET');
      expect(request.path, '/lyrics/abc123');
      expect(request.headers?.containsKey('If-None-Match'), isFalse);
      return _jsonResponse(
        200,
        _okRecord(),
        headers: {'etag': '"abc123-1"'},
      );
    });
    final store = _FakeStore();
    final repo = LyricsRepository(transport: transport, store: store);

    final first = await repo.load(_track);
    expect(first.status, LyricsStatus.found);
    expect(first.document?.synced, isTrue);
    expect(first.document?.lines.first.text, '故事的小黄花');
    expect(first.document?.lines.first.time, const Duration(seconds: 10));
    expect(transport.requests, hasLength(1));
    expect(store.data['abc123']?['status'], 'ok');
    expect(store.data['abc123']?['etag'], '"abc123-1"');
    expect(store.data['abc123']?['lines'], isA<List>());

    final second = await repo.load(_track);
    expect(second.status, LyricsStatus.found);
    expect(transport.requests, hasLength(1));
  });

  test('LyricsRepository revalidates with If-None-Match and reuses 304 cache',
      () async {
    final store = _FakeStore();
    final firstTransport = _FakeTransport(
      (request) async => _jsonResponse(200, _okRecord()),
    );
    await LyricsRepository(transport: firstTransport, store: store)
        .load(_track);

    final transport = _FakeTransport((request) async {
      expect(request.headers?['If-None-Match'], '"abc123-1"');
      return const LyricsHttpResponse(status: 304, headers: {'etag': '"abc123-1"'});
    });
    final repo = LyricsRepository(transport: transport, store: store);
    final result = await repo.load(_track);
    expect(result.status, LyricsStatus.found);
    expect(result.document?.lines, hasLength(2));
    expect(transport.requests, hasLength(1));
  });

  test('LyricsRepository forceRefresh bypasses ETag and falls back to stale',
      () async {
    final store = _FakeStore();
    await LyricsRepository(
      transport: _FakeTransport(
        (request) async => _jsonResponse(200, _okRecord()),
      ),
      store: store,
    ).load(_track);

    final failing = _FakeTransport((request) async {
      expect(request.path, '/lyrics/abc123?refresh=1');
      expect(request.headers?.containsKey('If-None-Match'), isFalse);
      throw Exception('tunnel down');
    });
    final repo = LyricsRepository(transport: failing, store: store);
    final result = await repo.load(_track, forceRefresh: true);
    expect(result.status, LyricsStatus.found);
    expect(result.document?.lines.first.text, '故事的小黄花');
    expect(failing.requests, hasLength(1));
  });

  test('LyricsRepository maps error record to LyricsException', () async {
    final transport = _FakeTransport((request) async {
      return _jsonResponse(200, <String, dynamic>{
        'track_id': 'abc123',
        'status': 'error',
        'version': 1,
        'etag': '"abc123-1"',
        'last_error': 'lrclib rate limited',
      });
    });
    final store = _FakeStore();
    final repo = LyricsRepository(transport: transport, store: store);
    await expectLater(
      repo.load(_track),
      throwsA(
        isA<LyricsException>().having(
          (e) => e.message,
          'message',
          'lrclib rate limited',
        ),
      ),
    );
    expect(store.data.containsKey('abc123'), isFalse);
  });

  test('LyricsRepository caches not_found and instrumental states', () async {
    final notFound = _FakeTransport(
      (request) async => _jsonResponse(200, <String, dynamic>{
        'track_id': 'abc123',
        'status': 'not_found',
        'version': 1,
        'etag': '"abc123-1"',
      }),
    );
    final store = _FakeStore();
    final repo = LyricsRepository(transport: notFound, store: store);
    final result = await repo.load(_track);
    expect(result.status, LyricsStatus.notFound);
    expect(store.data['abc123']?['status'], 'not_found');
    await repo.load(_track);
    expect(notFound.requests, hasLength(1));

    final instrumental = LyricsRepository(
      transport: _FakeTransport(
        (request) async => _jsonResponse(200, <String, dynamic>{
          'track_id': 'abc123',
          'status': 'instrumental',
          'version': 1,
          'etag': '"abc123-1"',
        }),
      ),
      store: _FakeStore(),
    );
    expect((await instrumental.load(_track)).status, LyricsStatus.instrumental);
  });

  test('LyricsRepository importManual sends PUT and updates memory/cache',
      () async {
    final transport = _FakeTransport((request) async {
      expect(request.method, 'PUT');
      expect(request.path, '/lyrics/abc123');
      expect(request.headers?['Content-Type'], contains('text/plain'));
      expect(utf8.decode(request.body!), '第一句\n第二句');
      return _jsonResponse(
        200,
        _okRecord(etag: '"abc123-2"', source: 'manual', synced: false),
        headers: {'etag': '"abc123-2"'},
      );
    });
    final store = _FakeStore();
    final repo = LyricsRepository(transport: transport, store: store);
    final result = await repo.importManual(_track, ' 第一句\n第二句 ');
    expect(result.status, LyricsStatus.found);
    expect(result.document?.synced, isFalse);
    expect(store.data['abc123']?['source'], 'manual');
    expect(store.data['abc123']?['etag'], '"abc123-2"');

    await repo.load(_track);
    expect(transport.requests, hasLength(1));
  });

  test('LyricsRepository rematch deletes override then refetches', () async {
    var putCount = 0;
    final transport = _FakeTransport((request) async {
      if (request.method == 'DELETE') {
        expect(request.path, '/lyrics/abc123');
        return _jsonResponse(200, {
          'track_id': 'abc123',
          'status': 'pending',
        });
      }
      expect(request.method, 'GET');
      expect(request.path, '/lyrics/abc123?refresh=1');
      putCount++;
      return _jsonResponse(
        200,
        _okRecord(etag: '"abc123-3"', source: 'lrc_file'),
        headers: {'etag': '"abc123-3"'},
      );
    });
    final store = _FakeStore()
      ..data['abc123'] = <String, dynamic>{
        ..._okRecord(etag: '"abc123-2"', source: 'manual'),
      };
    final repo = LyricsRepository(transport: transport, store: store);
    final result = await repo.rematch(_track);
    expect(result.status, LyricsStatus.found);
    expect(transport.requests.map((r) => r.method).toList(), ['DELETE', 'GET']);
    expect(putCount, 1);
    expect(store.data['abc123']?['etag'], '"abc123-3"');
  });

  test('LyricsRepository prefetch warms upcoming tracks via batch', () async {
    final transport = _FakeTransport((request) async {
      expect(request.method, 'POST');
      expect(request.path, '/lyrics/batch');
      final payload = jsonDecode(utf8.decode(request.body!)) as Map;
      expect(payload['ids'], ['next1', 'next2']);
      return _jsonResponse(200, <String, dynamic>{
        'items': <String, dynamic>{
          'next1': _okRecord(id: 'next1', etag: '"next1-1"'),
          'next2': <String, dynamic>{'track_id': 'next2', 'status': 'pending'},
        },
      });
    });
    final store = _FakeStore();
    final repo = LyricsRepository(transport: transport, store: store);
    await repo.prefetch(const [
      Track(id: 'next1', title: '下一首', artist: '歌手', ext: 'mp3'),
      Track(id: 'next2', title: '再下一首', artist: '歌手', ext: 'mp3'),
    ]);
    expect(transport.requests, hasLength(1));
    expect(store.data['next1']?['status'], 'ok');
    expect(store.data.containsKey('next2'), isFalse);

    final loaded = await repo.load(
      const Track(id: 'next1', title: '下一首', artist: '歌手', ext: 'mp3'),
    );
    expect(loaded.status, LyricsStatus.found);
    expect(transport.requests, hasLength(1));
  });

  test('LyricsRepository prefetch backs off after failed batch', () async {
    final transport = _FakeTransport(
      (request) async =>
          const LyricsHttpResponse(status: 500, headers: {}, body: []),
    );
    final store = _FakeStore();
    final repo = LyricsRepository(transport: transport, store: store);
    const upcoming = Track(id: 'cool1', title: '冷却', artist: '歌手', ext: 'mp3');
    await repo.prefetch(const [upcoming]);
    expect(transport.requests, hasLength(1));

    // 冷却期内再次预取同一曲目不应重复请求。
    await repo.prefetch(const [upcoming]);
    expect(transport.requests, hasLength(1));
  });

  test('IoLyricsCacheStore writes, reads and deletes json', () async {
    final dir = await Directory.systemTemp.createTemp('lyrics_cache_test');
    addTearDown(() => dir.delete(recursive: true));
    final store = IoLyricsCacheStore(directory: dir);
    await store.write('track_1', {
      'status': 'ok',
      'lines': [
        {'time_ms': 1000, 'text': 'hi'},
      ],
      'etag': '"track_1-1"',
    });
    final data = await store.read('track_1');
    expect(data?['status'], 'ok');
    expect(data?['etag'], '"track_1-1"');
    await store.delete('track_1');
    expect(await store.read('track_1'), isNull);
    expect(await store.read('missing'), isNull);
  });
}
