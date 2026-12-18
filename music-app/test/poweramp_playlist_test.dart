import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/cache/audio_cache_io.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/poweramp_playlist.dart';
import 'package:music_app/services/poweramp_playlist_writer_io.dart';
import 'package:music_app/stream/stream_proxy_io.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
}
