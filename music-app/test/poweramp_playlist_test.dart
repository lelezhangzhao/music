import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/cache/audio_cache_io.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/poweramp_playlist.dart';
import 'package:music_app/services/poweramp_playlist_writer_io.dart';
import 'package:music_app/services/tunnel_client.dart';
import 'package:music_app/stream/stream_proxy_io.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NotFoundTunnel extends TunnelClient {
  _NotFoundTunnel(this.requests);

  final List<String> requests;

  @override
  Future<TunnelResponse> request(
    String method,
    String path, {
    Map<String, String>? headers,
    Uint8List? body,
  }) async {
    requests.add(path);
    final state = TunnelStreamState(1);
    unawaited(state.controller.close());
    return TunnelResponse(
      streamId: 1,
      status: HttpStatus.notFound,
      headers: const <String, String>{},
      client: this,
      state: state,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('生成全库 M3U8：歌手 - 歌名 + 带扩展名的本机流地址', () {
    final tracks = [
      const Track(
        id: '1468a17e9ddbe22b',
        title: '红唇',
        artist: '王峰',
        ext: 'flac',
        duration: 245.4,
      ),
      const Track(
        id: 'abc',
        title: 'Say\nHello',
        artist: '',
        ext: 'MP3',
      ),
    ];
    final out = buildPowerampPlaylist(tracks, 'http://127.0.0.1:45678/');
    expect(
      out,
      '#EXTM3U\n'
      '#PLAYLIST:本地曲库\n'
      '#EXTINF:245,王峰 - 红唇\n'
      'http://127.0.0.1:45678/stream/1468a17e9ddbe22b.flac\n'
      '#EXTINF:-1,Say Hello\n'
      'http://127.0.0.1:45678/stream/abc.mp3\n',
    );
  });

  test('已有播放列表端口快速改写为新端口', () {
    const content = '#EXTM3U\n'
        '#PLAYLIST:本地曲库\n'
        '#EXTINF:245,王峰 - 红唇\n'
        'http://127.0.0.1:40647/stream/1468a17e9ddbe22b.flac\n'
        '#EXTINF:-1,Say Hello\n'
        'http://127.0.0.1:40647/stream/abc.mp3\n';
    expect(powerampPlaylistBaseOf(content), 'http://127.0.0.1:40647');
    expect(countPowerampPlaylistTracks(content), 2);
    final rewritten = rewritePowerampPlaylistBase(
      content,
      'http://127.0.0.1:43871/',
    );
    expect(rewritten, isNotNull);
    expect(
      rewritten,
      '#EXTM3U\n'
      '#PLAYLIST:本地曲库\n'
      '#EXTINF:245,王峰 - 红唇\n'
      'http://127.0.0.1:43871/stream/1468a17e9ddbe22b.flac\n'
      '#EXTINF:-1,Say Hello\n'
      'http://127.0.0.1:43871/stream/abc.mp3\n',
    );
    // 端口一致时无需改写
    expect(rewritePowerampPlaylistBase(content, 'http://127.0.0.1:40647'), isNull);
    // 不含本机流地址时不处理
    expect(rewritePowerampPlaylistBase('#EXTM3U\n', 'http://127.0.0.1:43871'), isNull);
  });

  test('读取/检测已导出的播放列表文件', () async {
    final tmp = await Directory.systemTemp.createTemp('poweramp_writer_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    expect(await powerampPlaylistFileExists(rootPath: tmp.path), isFalse);
    expect(
      await readPowerampPlaylist(cache: cache, rootPath: tmp.path),
      isNull,
    );
    await File('${tmp.path}/$powerampPlaylistFileName')
        .writeAsString('#EXTM3U\nhttp://127.0.0.1:40647/stream/abc.mp3\n');
    expect(await powerampPlaylistFileExists(rootPath: tmp.path), isTrue);
    expect(
      await readPowerampPlaylist(cache: cache, rootPath: tmp.path),
      contains('http://127.0.0.1:40647/stream/abc.mp3'),
    );
  });

  test('流代理兼容 /stream/{id}.{ext} 并命中本地缓存', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('stream_proxy_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    await File('${filesDir.path}/abc123.mp3').writeAsBytes([1, 2, 3, 4]);
    final index = <String, dynamic>{
      'version': 1,
      'entries': {
        'abc123': {
          'file': 'abc123.mp3',
          'size': 4,
          'ext': 'mp3',
          'created_at': 1,
          'title': '歌',
          'artist': '人',
        },
      },
      'stats': <String, dynamic>{},
    };
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(index));

    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    // 旧命名启动时迁移为「歌手 - 歌名.ext」
    expect(await File('${filesDir.path}/人 - 歌.mp3').exists(), isTrue);
    expect(await File('${filesDir.path}/abc123.mp3').exists(), isFalse);

    final proxy = IoStreamProxy(cache: cache);
    await proxy.start(() async => null);
    addTearDown(() async {
      await proxy.stop();
    });
    // Flutter 测试默认拦截真实 HTTP，这里需要访问本机回环流代理
    final savedOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = savedOverrides);
    final client = HttpClient();
    addTearDown(client.close);

    final req = await client.getUrl(
      Uri.parse('${proxy.baseUrl}/stream/abc123.mp3'),
    );
    final res = await req.close();
    expect(res.statusCode, HttpStatus.ok);
    expect(res.headers.contentType?.mimeType, 'audio/mpeg');
    final bytes = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    expect(bytes, [1, 2, 3, 4]);

    final rangeReq = await client.getUrl(
      Uri.parse('${proxy.baseUrl}/stream/abc123.mp3'),
    );
    rangeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=1-2');
    final rangeRes = await rangeReq.close();
    expect(rangeRes.statusCode, HttpStatus.partialContent);
    final rangeBytes =
        await rangeRes.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    expect(rangeBytes, [2, 3]);
  });

  test('曲库指纹由总数与首尾曲目 ID 决定', () {
    final tracks = [
      const Track(id: 'a', title: 'A', artist: 'x', ext: 'mp3'),
      const Track(id: 'b', title: 'B', artist: 'x', ext: 'mp3'),
      const Track(id: 'c', title: 'C', artist: 'x', ext: 'mp3'),
    ];
    expect(powerampLibraryFingerprint(tracks), '3|a|c');
    expect(powerampLibraryFingerprint(const []), '0||');
    expect(
      powerampLibraryFingerprintByIds(total: 3, firstId: 'a', lastId: 'c'),
      powerampLibraryFingerprint(tracks),
    );
  });

  test('并发分页拉取全库：按页序合并、重试失败页且并发受控', () async {
    final all = List<Track>.generate(
      11,
      (i) => Track(id: 'id$i', title: '歌$i', artist: '歌手', ext: 'mp3'),
    );
    var inFlight = 0;
    var maxInFlight = 0;
    var failedOnce = false;
    final requests = <int>[];
    final tracks = await fetchAllTracksForPlaylist(
      pageSize: 3,
      concurrency: 3,
      retryDelay: const Duration(milliseconds: 1),
      fetchPage: (limit, offset) async {
        requests.add(offset);
        inFlight++;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        try {
          if (offset == 6 && !failedOnce) {
            failedOnce = true;
            throw Exception('temporary failure');
          }
          final end = (offset + limit) > all.length
              ? all.length
              : offset + limit;
          final slice =
              offset >= all.length ? <Track>[] : all.sublist(offset, end);
          return TrackPage(
            tracks: slice,
            total: all.length,
            limit: limit,
            offset: offset,
            agent: null,
          );
        } finally {
          inFlight--;
        }
      },
    );
    expect(tracks.map((t) => t.id).toList(), all.map((t) => t.id).toList());
    expect(requests.where((o) => o == 6).length, 2);
    expect(maxInFlight, greaterThan(1));
    expect(maxInFlight, lessThanOrEqualTo(3));
  });

  test('分页拉取按 ID 去重并跳过空 ID', () async {
    final pages = <int, List<Track>>{
      0: const [
        Track(id: 'a', title: 'A', artist: '', ext: 'mp3'),
        Track(id: '', title: '空', artist: '', ext: 'mp3'),
        Track(id: 'b', title: 'B', artist: '', ext: 'mp3'),
      ],
      2: const [
        Track(id: 'b', title: 'B2', artist: '', ext: 'mp3'),
        Track(id: 'c', title: 'C', artist: '', ext: 'mp3'),
      ],
    };
    final tracks = await fetchAllTracksForPlaylist(
      pageSize: 2,
      concurrency: 2,
      retryDelay: const Duration(milliseconds: 1),
      fetchPage: (limit, offset) async => TrackPage(
        tracks: pages[offset] ?? const [],
        total: 5,
        limit: limit,
        offset: offset,
        agent: null,
      ),
    );
    expect(tracks.map((t) => t.id).toList(), ['a', 'b', 'c']);
  });

  test('分页拉取可被取消', () async {
    var canceled = false;
    await expectLater(
      fetchAllTracksForPlaylist(
        pageSize: 2,
        concurrency: 2,
        retryDelay: const Duration(milliseconds: 1),
        isCanceled: () => canceled,
        fetchPage: (limit, offset) async {
          canceled = true;
          return TrackPage(
            tracks: const [
              Track(id: 'a', title: 'A', artist: '', ext: 'mp3'),
            ],
            total: 10,
            limit: limit,
            offset: offset,
            agent: null,
          );
        },
      ),
      throwsA(isA<PowerampPlaylistException>()),
    );
  });

  test('分页拉取重试耗尽后抛出 PowerampPlaylistException', () async {
    await expectLater(
      fetchAllTracksForPlaylist(
        pageSize: 2,
        concurrency: 2,
        maxAttempts: 2,
        retryDelay: const Duration(milliseconds: 1),
        fetchPage: (limit, offset) async {
          throw Exception('boom');
        },
      ),
      throwsA(
        isA<PowerampPlaylistException>().having(
          (e) => e.message,
          'message',
          contains('拉取曲库失败'),
        ),
      ),
    );
  });

  test('流代理上游 404 时回调通知曲目 ID 失效', () async {
    final tmp = await Directory.systemTemp.createTemp('stream_proxy_404_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final proxy = IoStreamProxy();
    final requests = <String>[];
    final missing = <String>[];
    proxy.setUpstreamNotFoundListener(missing.add);
    await proxy.start(() async => _NotFoundTunnel(requests));
    addTearDown(() async {
      await proxy.stop();
    });
    final savedOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = savedOverrides);
    final client = HttpClient();
    addTearDown(client.close);

    final req = await client.getUrl(
      Uri.parse('${proxy.baseUrl}/stream/oldtrackid.mp3'),
    );
    final res = await req.close();
    expect(res.statusCode, HttpStatus.notFound);
    await res.drain<void>();
    expect(requests, ['/stream/oldtrackid']);
    expect(missing, ['oldtrackid']);
  });
}
