import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/cache/audio_cache_base.dart';
import 'package:music_app/cache/audio_cache_io.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/tunnel_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('淘汰顺序：播放次数少的先删，其次最久未播放（时间最老）', () {
    final entries = <String, CacheEntryInfo>{
      'a': const CacheEntryInfo(
          file: 'a.mp3', size: 10, ext: 'mp3', createdAt: 1),
      'b': const CacheEntryInfo(
          file: 'b.mp3', size: 10, ext: 'mp3', createdAt: 2),
      'c': const CacheEntryInfo(
          file: 'c.mp3', size: 10, ext: 'mp3', createdAt: 3),
      'd': const CacheEntryInfo(
          file: 'd.mp3', size: 10, ext: 'mp3', createdAt: 4),
    };
    final stats = <String, TrackPlayStat>{
      'a': TrackPlayStat(playCount: 1, lastPlayedAt: 100), // 次数最少且最老
      'b': TrackPlayStat(playCount: 1, lastPlayedAt: 200), // 次数相同但更新
      'c': TrackPlayStat(playCount: 2, lastPlayedAt: 50), // 次数多但很老
      'd': TrackPlayStat(playCount: 5, lastPlayedAt: 10), // 次数最多
    };
    expect(computeEvictionOrder(entries, stats), ['a', 'b', 'c', 'd']);
    expect(
      computeEvictionOrder(entries, stats, protect: {'a'}),
      ['b', 'c', 'd'],
    );
  });

  test('初始化时超过上限：按规则淘汰并保护正在播放的歌曲', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    for (final id in ['a', 'b', 'c', 'd']) {
      await File('${filesDir.path}/$id.mp3')
          .writeAsBytes(List<int>.filled(200, 1));
    }
    final index = <String, dynamic>{
      'version': 1,
      'entries': {
        'a': {'file': 'a.mp3', 'size': 200, 'ext': 'mp3', 'created_at': 1},
        'b': {'file': 'b.mp3', 'size': 200, 'ext': 'mp3', 'created_at': 2},
        'c': {'file': 'c.mp3', 'size': 200, 'ext': 'mp3', 'created_at': 3},
        'd': {'file': 'd.mp3', 'size': 200, 'ext': 'mp3', 'created_at': 4},
      },
      'stats': {
        'a': {'play_count': 1, 'last_played_at': 100},
        'b': {'play_count': 1, 'last_played_at': 200},
        'c': {'play_count': 3, 'last_played_at': 50},
        'd': {'play_count': 2, 'last_played_at': 10},
      },
    };
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(index));

    // 上限 400 字节，仅能容纳 2 首；当前播放 'd' 受保护
    final cache = IoAudioCache(directory: tmp, initialLimitBytes: 400);
    cache.setNowPlaying('d');
    await cache.ensureInitialized();

    // 淘汰序：a(1 次,100) → b(1 次,200) → c(3 次,50)；d 受保护
    expect(cache.isSupported, isTrue);
    expect(cache.stats.entryCount, 2);
    expect(cache.stats.usedBytes, 400);
    expect(await File('${filesDir.path}/a.mp3').exists(), isFalse);
    expect(await File('${filesDir.path}/b.mp3').exists(), isFalse);
    expect(await File('${filesDir.path}/c.mp3').exists(), isTrue);
    expect(await File('${filesDir.path}/d.mp3').exists(), isTrue);

    // 索引已同步落盘，播放统计全部保留
    final saved = jsonDecode(
      await File('${tmp.path}/audio_cache/index.json').readAsString(),
    ) as Map<String, dynamic>;
    expect((saved['entries'] as Map).keys.toSet(), {'c', 'd'});
    expect((saved['stats'] as Map).length, 4);
  });

  test('启动对账：保留未知普通文件并清理残留 .part 文件', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    await File('${filesDir.path}/c.mp3').writeAsBytes(List<int>.filled(120, 1));
    await File('${filesDir.path}/orphan.mp3')
        .writeAsBytes(List<int>.filled(50, 1));
    await File('${filesDir.path}/broken.part')
        .writeAsBytes(List<int>.filled(30, 1));
    final index = <String, dynamic>{
      'version': 1,
      'entries': {
        'c': {'file': 'c.mp3', 'size': 999, 'ext': 'mp3', 'created_at': 3},
        'gone': {
          'file': 'gone.mp3',
          'size': 200,
          'ext': 'mp3',
          'created_at': 1
        },
      },
      'stats': {
        'c': {'play_count': 1, 'last_played_at': 10}
      },
    };
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(index));

    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();

    expect(cache.isSupported, isTrue);
    expect(cache.stats.entryCount, 1);
    expect(cache.stats.usedBytes, 120); // 以真实文件大小校正
    expect(await File('${filesDir.path}/c.mp3').exists(), isTrue);
    // 未知普通文件可能是用户/其它应用放置的，对账不能误删
    expect(await File('${filesDir.path}/orphan.mp3').exists(), isTrue);
    expect(await File('${filesDir.path}/broken.part').exists(), isFalse);
  });

  test('启动对账：旧命名迁移为「歌手 - 歌名.ext」，重名自动加序号', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    for (final id in ['t1', 't2', 't3']) {
      await File('${filesDir.path}/$id.mp3')
          .writeAsBytes(List<int>.filled(10, 1));
    }
    final index = <String, dynamic>{
      'version': 1,
      'entries': {
        't1': {
          'file': 't1.mp3',
          'size': 10,
          'ext': 'mp3',
          'created_at': 1,
          'title': '红唇',
          'artist': '王峰',
        },
        't2': {
          'file': 't2.mp3',
          'size': 10,
          'ext': 'mp3',
          'created_at': 2,
          'title': '红唇',
          'artist': '王峰',
        },
        't3': {
          'file': 't3.mp3',
          'size': 10,
          'ext': 'mp3',
          'created_at': 3,
          'title': 'Back: In/Black',
          'artist': 'AC/DC',
        },
      },
      'stats': <String, dynamic>{},
    };
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(index));

    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();

    expect(cache.isSupported, isTrue);
    expect(cache.stats.entryCount, 3);
    expect(await File('${filesDir.path}/王峰 - 红唇.mp3').exists(), isTrue);
    expect(await File('${filesDir.path}/王峰 - 红唇 (2).mp3').exists(), isTrue);
    expect(await File('${filesDir.path}/AC DC - Back In Black.mp3').exists(),
        isTrue);
    expect(await File('${filesDir.path}/t1.mp3').exists(), isFalse);
    expect(cache.stats.usedBytes, 30);
    final saved = jsonDecode(
      await File('${tmp.path}/audio_cache/index.json').readAsString(),
    ) as Map<String, dynamic>;
    final entries = saved['entries'] as Map;
    expect((entries['t1'] as Map)['file'], '王峰 - 红唇.mp3');
    expect((entries['t2'] as Map)['file'], '王峰 - 红唇 (2).mp3');
    expect((entries['t3'] as Map)['file'], 'AC DC - Back In Black.mp3');
  });

  test('播放统计：index.json 写入 500ms 防抖合并，clear 立即落盘', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    await cache.clear();
    final indexFile = File('${tmp.path}/audio_cache/index.json');
    Future<TunnelClient?> noTunnel() async => null;
    const track =
        Track(id: 't1', title: '歌', artist: '手', ext: 'mp3', size: 10);

    cache.recordPlayback(track, noTunnel);
    cache.recordPlayback(track, noTunnel);
    cache.recordPlayback(track, noTunnel);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    var saved =
        jsonDecode(await indexFile.readAsString()) as Map<String, dynamic>;
    // 防抖窗口内尚未落盘
    expect((saved['stats'] as Map).containsKey('t1'), isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 1100));
    saved = jsonDecode(await indexFile.readAsString()) as Map<String, dynamic>;
    // 三次连续播放合并为一次写入，计数完整保留
    expect(((saved['stats'] as Map)['t1'] as Map)['play_count'], 3);

    const track2 =
        Track(id: 't2', title: '歌2', artist: '手', ext: 'mp3', size: 10);
    cache.recordPlayback(track2, noTunnel);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await cache.clear();
    saved = jsonDecode(await indexFile.readAsString()) as Map<String, dynamic>;
    expect((saved['stats'] as Map).containsKey('t2'), isTrue);
    cache.dispose();
  });

  test('播放统计：超过 200 条时按最近播放时间保留最新', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    final stats = <String, dynamic>{
      for (var i = 0; i < 250; i++)
        's$i': {'play_count': 1, 'last_played_at': i},
    };
    await File('${tmp.path}/audio_cache/index.json').writeAsString(
      jsonEncode(
          <String, dynamic>{'version': 1, 'entries': {}, 'stats': stats}),
    );
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    // clear 不删除播放统计，同时触发一次同步落盘
    await cache.clear();
    final saved = jsonDecode(
      await File('${tmp.path}/audio_cache/index.json').readAsString(),
    ) as Map<String, dynamic>;
    final kept = (saved['stats'] as Map).keys.cast<String>().toSet();
    expect(kept.length, 200);
    expect(kept.contains('s249'), isTrue);
    expect(kept.contains('s50'), isTrue);
    expect(kept.contains('s49'), isFalse);
    cache.dispose();
  });

  test('后台缓存：Range 分片下载完整校验后写入索引', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final data = List<int>.generate(1200000, (i) => (i * 31) & 0xff);
    final tunnel = _FakeTunnel(data);
    const track = Track(
      id: 't1',
      title: '歌',
      artist: '手',
      ext: 'mp3',
      size: 1200000,
    );
    cache.recordPlayback(track, () async => tunnel);
    await _waitFor(() => cache.stats.entryCount == 1);
    expect(tunnel.ranges.length, 3); // 512KB + 512KB + 剩余
    expect(tunnel.ranges.first, 'bytes=0-524287');
    expect(tunnel.ranges[1], 'bytes=524288-1048575');
    final stored = File('${tmp.path}/audio_cache/files/手 - 歌.mp3');
    expect(await stored.exists(), isTrue);
    expect(await stored.length(), data.length);
    final bytes = await stored.readAsBytes();
    expect(bytes[0], data[0]);
    expect(bytes[data.length - 1], data.last);
    expect(cache.stats.usedBytes, data.length);
    await cache.clear();
    cache.dispose();
  });

  test('后台缓存：分片长度与 content-range 不符时不落盘', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final data = List<int>.generate(800000, (i) => 1);
    final tunnel = _FakeTunnel(data, truncateTo: 400000);
    const track = Track(
      id: 'bad',
      title: '半截',
      artist: '手',
      ext: 'mp3',
      size: 800000,
    );
    cache.recordPlayback(track, () async => tunnel);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(cache.stats.entryCount, 0);
    expect(
      await File('${tmp.path}/audio_cache/files/bad.part').exists(),
      isFalse,
    );
    await cache.clear();
    cache.dispose();
  });

  test('后台缓存：无法确定总长度时放弃缓存', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final tunnel = _FakeTunnel(
      List<int>.filled(100, 2),
      ignoreRange: true,
      omitLength: true,
    );
    const track = Track(id: 'nolen', title: '无长度', artist: '手', ext: 'mp3');
    cache.recordPlayback(track, () async => tunnel);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(cache.stats.entryCount, 0);
    expect(
      await File('${tmp.path}/audio_cache/files/nolen.part').exists(),
      isFalse,
    );
    await cache.clear();
    cache.dispose();
  });

  test('后台缓存：对端不支持 Range 时回退整首下载并校验长度', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final data = List<int>.generate(200000, (i) => (i * 7) & 0xff);
    final tunnel = _FakeTunnel(data, ignoreRange: true);
    const track = Track(
      id: 'whole',
      title: '整首',
      artist: '手',
      ext: 'mp3',
      size: 200000,
    );
    cache.recordPlayback(track, () async => tunnel);
    await _waitFor(() => cache.stats.entryCount == 1);
    final stored = File('${tmp.path}/audio_cache/files/手 - 整首.mp3');
    expect(await stored.exists(), isTrue);
    expect(await stored.length(), data.length);
    await cache.clear();
    cache.dispose();
  });

  test('ensureInitialized 幂等：就绪后重复调用不重新加载索引', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    await File('${filesDir.path}/a.mp3').writeAsBytes([1]);
    final indexFile = File('${tmp.path}/audio_cache/index.json');
    await indexFile.writeAsString(
      jsonEncode(<String, dynamic>{
        'version': 1,
        'entries': {
          'a': {'file': 'a.mp3', 'size': 1, 'ext': 'mp3', 'created_at': 1},
        },
        'stats': <String, dynamic>{},
      }),
    );

    final cache = IoAudioCache(directory: tmp);
    await Future.wait([cache.ensureInitialized(), cache.ensureInitialized()]);
    expect(cache.isSupported, isTrue);
    expect(cache.stats.entryCount, 1);

    // 已就绪后外部改动 index.json，再次等待应直接返回而不重置内存索引
    await File('${filesDir.path}/b.mp3').writeAsBytes([1, 2]);
    await indexFile.writeAsString(
      jsonEncode(<String, dynamic>{
        'version': 1,
        'entries': {
          'a': {'file': 'a.mp3', 'size': 1, 'ext': 'mp3', 'created_at': 1},
          'b': {'file': 'b.mp3', 'size': 2, 'ext': 'mp3', 'created_at': 2},
        },
        'stats': <String, dynamic>{},
      }),
    );
    await cache.ensureInitialized();
    expect(cache.stats.entryCount, 1);
    cache.dispose();
  });
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待条件超时');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// 测试用假隧道：按 Range 返回 206 分片，可模拟截断/不支持 Range/缺长度。
class _FakeTunnel extends TunnelClient {
  _FakeTunnel(
    this.data, {
    this.ignoreRange = false,
    this.omitLength = false,
    this.truncateTo,
  });

  final List<int> data;
  final bool ignoreRange;
  final bool omitLength;
  final int? truncateTo;
  final List<String> ranges = <String>[];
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
    final state = TunnelStreamState(_nextId++);
    final total = data.length;
    var status = 200;
    var sliceStart = 0;
    var sliceEnd = total - 1;
    final responseHeaders = <String, String>{};
    final range = headers?['range'];
    if (!ignoreRange && range != null && range.startsWith('bytes=')) {
      ranges.add(range);
      final parts = range.substring(6).split('-');
      sliceStart = int.parse(parts[0]);
      sliceEnd = int.parse(parts[1]);
      if (sliceEnd >= total) sliceEnd = total - 1;
      if (sliceStart < 0 || sliceStart > sliceEnd || sliceStart >= total) {
        status = 416;
      } else {
        status = 206;
        responseHeaders['content-range'] = 'bytes $sliceStart-$sliceEnd/$total';
      }
    }
    final length = status == 416 ? 0 : sliceEnd - sliceStart + 1;
    if (!omitLength) responseHeaders['content-length'] = '$length';
    final response = TunnelResponse(
      streamId: state.id,
      status: status,
      headers: responseHeaders,
      client: this,
      state: state,
    );
    state.head.complete(response);
    unawaited(() async {
      if (status == 200 || status == 206) {
        final payload = data.sublist(sliceStart, sliceEnd + 1);
        final limit = truncateTo != null && truncateTo! < payload.length
            ? truncateTo!
            : payload.length;
        for (var i = 0; i < limit; i += 16384) {
          if (state.controller.isClosed) return;
          final end = i + 16384 < limit ? i + 16384 : limit;
          state.controller.add(Uint8List.fromList(payload.sublist(i, end)));
        }
      }
      if (!state.controller.isClosed) await state.controller.close();
    }());
    return response;
  }
}
