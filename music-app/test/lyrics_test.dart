import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:music_app/lyrics/lrc.dart';
import 'package:music_app/lyrics/lyrics_cache_base.dart';
import 'package:music_app/lyrics/lyrics_cache_io.dart';
import 'package:music_app/lyrics/lyrics_repository.dart';
import 'package:music_app/models/models.dart';

class _FakeStore implements LyricsCacheStore {
  final Map<String, Map<String, dynamic>> data = {};

  @override
  Future<Map<String, dynamic>?> read(String trackId) async => data[trackId];

  @override
  Future<void> write(String trackId, Map<String, dynamic> data) async {
    this.data[trackId] = Map<String, dynamic>.from(data);
  }
}

void main() {
  test('parseSyncedLrc handles multi timestamps, offset, metadata and enhanced tags', () {
    const raw = '''
[ti:测试歌曲]
[ar:测试歌手]
[offset:500]
[00:01.00]第一句
[00:12]最后一句
[00:05.500][00:10.000]重复句 <00:05.600>
''';
    final doc = parseSyncedLrc(raw);
    expect(doc.synced, isTrue);
    expect(doc.lines.map((l) => l.text).toList(), ['第一句', '重复句', '重复句', '最后一句']);
    expect(doc.lines[0].time, const Duration(milliseconds: 500));
    expect(doc.lines[1].time, const Duration(milliseconds: 5000));
    expect(doc.lines[2].time, const Duration(milliseconds: 9500));
    expect(doc.lines[3].time, const Duration(milliseconds: 11500));
    expect(doc.indexAt(Duration.zero), -1);
    expect(doc.indexAt(const Duration(milliseconds: 500)), 0);
    expect(doc.indexAt(const Duration(milliseconds: 4999)), 0);
    expect(doc.indexAt(const Duration(milliseconds: 5000)), 1);
    expect(doc.indexAt(const Duration(seconds: 11)), 2);
    expect(doc.indexAt(const Duration(milliseconds: 9500)), 2);
    expect(doc.indexAt(const Duration(seconds: 20)), 3);
  });

  test('parsePlainLyrics keeps lines and has no timeline', () {
    final doc = parsePlainLyrics(' 第一行 \n\n 第二行\n');
    expect(doc.synced, isFalse);
    expect(doc.lines.map((l) => l.text).toList(), ['第一行', '第二行']);
    expect(doc.indexAt(const Duration(seconds: 10)), -1);
  });

  test('pickBestLrclibCandidate prefers synced lyrics and closest duration', () {
    final items = <Map<String, dynamic>>[
      {
        'trackName': '晴天',
        'duration': 270.0,
        'instrumental': true,
        'syncedLyrics': null,
        'plainLyrics': null,
      },
      {
        'trackName': '晴天',
        'duration': 300.0,
        'instrumental': false,
        'syncedLyrics': '[00:01]B',
        'plainLyrics': 'B',
      },
      {
        'trackName': '晴天',
        'duration': 269.5,
        'instrumental': false,
        'syncedLyrics': '[00:01]A',
        'plainLyrics': 'A',
      },
    ];
    final best = pickBestLrclibCandidate(items, 269.2);
    expect(best?['syncedLyrics'], '[00:01]A');
    expect(pickBestLrclibCandidate(const [], 100), isNull);
  });

  test('LyricsRepository fetches LRCLIB once then serves from cache', () async {
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      if (request.url.path == '/api/get') {
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'id': 1,
            'trackName': '晴天',
            'artistName': '周杰伦',
            'duration': 269.0,
            'instrumental': false,
            'syncedLyrics': '[00:10.00]故事的小黄花\n[00:15.50]从出生那年就飘着',
            'plainLyrics': '故事的小黄花\n从出生那年就飘着',
          })),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('[]', 200);
    });
    final store = _FakeStore();
    final repo = LyricsRepository(client: client, store: store);
    const track = Track(
      id: 'abc123',
      title: '晴天',
      artist: '周杰伦',
      ext: 'flac',
      duration: 269.0,
    );
    final first = await repo.load(track);
    expect(first.status, LyricsStatus.found);
    expect(first.document?.synced, isTrue);
    expect(first.document?.lines.first.text, '故事的小黄花');
    expect(requests, 1);
    expect(store.data['abc123']?['status'], 'ok');

    final second = await repo.load(track);
    expect(second.status, LyricsStatus.found);
    expect(requests, 1);
  });

  test('LyricsRepository caches not_found result', () async {
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      if (request.url.path == '/api/search') {
        return http.Response('[]', 200);
      }
      return http.Response('Not Found', 404);
    });
    final store = _FakeStore();
    final repo = LyricsRepository(client: client, store: store);
    const track = Track(
      id: 'nope',
      title: '不存在的歌',
      artist: '某人',
      ext: 'mp3',
      duration: 180,
    );
    final first = await repo.load(track);
    expect(first.status, LyricsStatus.notFound);
    expect(store.data['nope']?['status'], 'not_found');
    final countAfterFirst = requests;
    final second = await repo.load(track);
    expect(second.status, LyricsStatus.notFound);
    expect(requests, countAfterFirst);
  });

  test('IoLyricsCacheStore writes and reads json', () async {
    final dir = await Directory.systemTemp.createTemp('lyrics_cache_test');
    addTearDown(() => dir.delete(recursive: true));
    final store = IoLyricsCacheStore(directory: dir);
    await store.write('track_1', {
      'status': 'ok',
      'synced': '[00:01.00]hi',
    });
    final data = await store.read('track_1');
    expect(data?['status'], 'ok');
    expect(data?['synced'], '[00:01.00]hi');
    expect(await store.read('missing'), isNull);
  });
}
