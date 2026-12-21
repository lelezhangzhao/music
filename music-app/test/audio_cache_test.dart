import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/cache/audio_cache_base.dart';
import 'package:music_app/cache/audio_cache_io.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/tunnel_client.dart';
import 'package:music_app/stream/stream_policy.dart';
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

  test('缓存变体：entry key、序列化往返与同曲目淘汰优先级', () {
    expect(cacheEntryKey('t1', cacheVariantOrig), 't1');
    expect(cacheEntryKey('t1', cacheVariantLow128), 't1@low128');
    expect(cacheTrackIdOf('t1@low128'), 't1');
    expect(cacheTrackIdOf('t1'), 't1');

    // 旧索引缺少 variant 字段时归一化为 orig
    const legacy = CacheEntryInfo(
        file: 'a.mp3', size: 10, ext: 'mp3', createdAt: 1);
    expect(legacy.variant, cacheVariantOrig);
    final decoded = CacheEntryInfo.fromJson(<String, dynamic>{
      'file': 'a.mp3',
      'size': 10,
      'ext': 'mp3',
      'created_at': 1,
    });
    expect(decoded.variant, cacheVariantOrig);

    const low = CacheEntryInfo(
      file: 'b.mp3',
      size: 5,
      ext: 'mp3',
      createdAt: 2,
      variant: cacheVariantLow128,
    );
    expect(low.toJson()['variant'], 'low128');
    expect(CacheEntryInfo.fromJson(low.toJson()).variant, cacheVariantLow128);

    // 同一曲目 orig（体积大）应先于 low128 淘汰，即使 orig 缓存时间更新
    final entries = <String, CacheEntryInfo>{
      't1': const CacheEntryInfo(
          file: 'o.flac', size: 100, ext: 'flac', createdAt: 99),
      't1@low128': const CacheEntryInfo(
          file: 'l.mp3',
          size: 20,
          ext: 'mp3',
          createdAt: 1,
          variant: cacheVariantLow128),
    };
    final stats = <String, TrackPlayStat>{
      't1': TrackPlayStat(playCount: 1, lastPlayedAt: 100),
    };
    expect(computeEvictionOrder(entries, stats), ['t1', 't1@low128']);
    expect(
      computeEvictionOrder(entries, stats, protect: {'t1@low128'}),
      ['t1'],
    );
  });

  test('启动对账：索引 v2 保留 low 变体记录与文件名', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    final data = List<int>.filled(12, 3);
    await File('${filesDir.path}/歌手 - 歌 (128K).mp3').writeAsBytes(data);
    final index = <String, dynamic>{
      'version': 2,
      'entries': {
        'x@low128': {
          'file': '歌手 - 歌 (128K).mp3',
          'size': 12,
          'ext': 'mp3',
          'created_at': 1,
          'title': '歌',
          'artist': '歌手',
          'variant': 'low128',
        },
      },
      'stats': <String, dynamic>{},
    };
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(index));

    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    expect(cache.isSupported, isTrue);
    expect(cache.hasVariant('x', cacheVariantLow128), isTrue);
    expect(cache.hasVariant('x', cacheVariantOrig), isFalse);
    expect(cache.availableVariants('x'), [cacheVariantLow128]);
    expect(cache.cachedPath('x'), isNull);
    final path = cache.cachedPath('x', variant: cacheVariantLow128);
    expect(path, '${filesDir.path}/歌手 - 歌 (128K).mp3');
    expect(await File(path!).exists(), isTrue);
    expect(cache.stats.usedBytes, 12);
    final saved = jsonDecode(
      await File('${tmp.path}/audio_cache/index.json').readAsString(),
    ) as Map<String, dynamic>;
    final entry = (saved['entries'] as Map)['x@low128'] as Map;
    expect(entry['variant'], 'low128');
    expect(entry['file'], '歌手 - 歌 (128K).mp3');
    cache.dispose();
  });

  test('中继省流：Agent 支持转码时先缓存 low 再后台缓存原文件', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final now = 1700000000000;
    final cache = IoAudioCache(directory: tmp, nowMs: () => now);
    await cache.ensureInitialized();
    final lowData = List<int>.generate(120000, (i) => (i * 7) & 0xff);
    final origData = List<int>.generate(200000, (i) => (i * 13) & 0xff);
    final tunnel = _FakeTunnel(
      origData,
      lowData: lowData,
      contentType: 'audio/flac',
    );
    const track = Track(
      id: 'h1',
      title: '重曲',
      artist: '歌手',
      ext: 'flac',
      size: 200000,
      duration: 10,
    );
    final policy = StreamPolicy(
      route: StreamRoute.relay,
      transcodeSupported: true,
    );
    cache.recordPlayback(track, () async => tunnel, policy: policy);
    await _waitFor(() =>
        cache.hasVariant('h1', cacheVariantLow128) &&
        cache.hasVariant('h1', cacheVariantOrig));

    expect(cache.stats.trackCount, 1);
    expect(cache.stats.entryCount, 2);
    expect(cache.stats.origCount, 1);
    expect(cache.stats.lowCount, 1);
    expect(
      cache.availableVariants('h1').toSet(),
      {cacheVariantLow128, cacheVariantOrig},
    );
    expect(tunnel.paths, everyElement('/stream/h1'));
    // 先 low（保底）后 orig（后台升档）
    expect(tunnel.requestHeaders.first['x-stream-quality'], 'low');
    expect(tunnel.requestHeaders.first['x-stream-mode'], 'relay');
    expect(tunnel.requestHeaders.first['priority'], 'background');
    expect(tunnel.requestHeaders.first['flow-window'], '65536');
    expect(
      tunnel.requestHeaders
          .where((h) => h['x-stream-quality'] == 'low')
          .length,
      1,
    );
    final origHeaders = tunnel.requestHeaders
        .where((h) => h['x-stream-quality'] == 'orig')
        .toList();
    expect(origHeaders, isNotEmpty);
    for (final headers in origHeaders) {
      expect(headers['x-stream-mode'], 'relay');
      expect(headers.containsKey('flow-window'), isFalse);
    }
    final storedLow =
        File('${tmp.path}/audio_cache/files/歌手 - 重曲 (128K).mp3');
    final storedOrig = File('${tmp.path}/audio_cache/files/歌手 - 重曲.flac');
    expect(await storedLow.exists(), isTrue);
    expect(await storedLow.length(), lowData.length);
    expect(await storedOrig.exists(), isTrue);
    expect(await storedOrig.length(), origData.length);
    expect(await File('${tmp.path}/audio_cache/files/h1.low.part').exists(),
        isFalse);
    expect(cache.stats.usedBytes, lowData.length + origData.length);
    expect(cache.cachedPath('h1'), storedOrig.path);
    expect(
      cache.cachedPath('h1', variant: cacheVariantLow128),
      storedLow.path,
    );
    final saved = jsonDecode(
      await File('${tmp.path}/audio_cache/index.json').readAsString(),
    ) as Map<String, dynamic>;
    expect(saved['version'], 3);
    expect(
      saved['low_max_bytes'],
      lowVariantLimitBytesFor(defaultCacheLimitBytes),
    );
    final entries = saved['entries'] as Map;
    expect((entries['h1'] as Map)['variant'], 'orig');
    expect((entries['h1@low128'] as Map)['variant'], 'low128');
    expect((entries['h1@low128'] as Map)['ext'], 'mp3');
    expect((entries['h1@low128'] as Map)['last_used_at'], now);
    expect((entries['h1'] as Map)['last_used_at'], now);
    await cache.clear();
    cache.dispose();
  });

  test('强制 low：直连路径先低后高双缓存且不携带 relay 模式头', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final lowData = List<int>.filled(80000, 5);
    final origData = List<int>.filled(150000, 6);
    final tunnel = _FakeTunnel(
      origData,
      lowData: lowData,
      contentType: 'audio/flac',
    );
    const track = Track(
      id: 'f1',
      title: '重曲',
      artist: '歌手',
      ext: 'flac',
      size: 150000,
      duration: 200,
    );
    final policy = StreamPolicy(
      route: StreamRoute.direct,
      transcodeSupported: true,
      forceLow: true,
    );
    cache.recordPlayback(track, () async => tunnel, policy: policy);
    await _waitFor(() =>
        cache.hasVariant('f1', cacheVariantLow128) &&
        cache.hasVariant('f1', cacheVariantOrig));
    final lowHeaders = tunnel.requestHeaders
        .where((h) => h['x-stream-quality'] == 'low')
        .toList();
    expect(lowHeaders, isNotEmpty);
    for (final headers in lowHeaders) {
      expect(headers['priority'], 'background');
      expect(headers['flow-window'], '65536');
    }
    for (final headers in tunnel.requestHeaders) {
      expect(headers.containsKey('x-stream-mode'), isFalse);
    }
    expect(await File('${tmp.path}/audio_cache/files/歌手 - 重曲 (128K).mp3')
        .exists(), isTrue);
    expect(await File('${tmp.path}/audio_cache/files/歌手 - 重曲.flac').exists(),
        isTrue);
    await cache.clear();
    cache.dispose();
  });

  test('中继省流：Agent 尚未支持转码时只缓存原文件', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final tunnel = _FakeTunnel(List<int>.filled(100, 1));
    const track = Track(
      id: 'n1',
      title: '重曲',
      artist: '歌手',
      ext: 'flac',
      size: 100,
      duration: 240,
    );
    final policy = StreamPolicy(
      route: StreamRoute.relay,
      transcodeSupported: false,
    );
    cache.recordPlayback(track, () async => tunnel, policy: policy);
    await _waitFor(() => cache.hasVariant('n1', cacheVariantOrig));
    expect(cache.stats.entryCount, 1);
    expect(cache.hasVariant('n1', cacheVariantLow128), isFalse);
    expect(tunnel.ranges.length, 1);
    expect(tunnel.requestHeaders.length, 1);
    expect(tunnel.requestHeaders.single['x-stream-quality'], 'orig');
    expect(tunnel.requestHeaders.single['x-stream-mode'], 'relay');
    await cache.clear();
    cache.dispose();
  });

  test('中继省流：对端回退原文件时放弃 low 变体但保留原文件缓存', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final data = List<int>.filled(120000, 9);
    final tunnel = _FakeTunnel(
      data,
      variant: 'orig',
      contentType: 'audio/flac',
    );
    const track = Track(
      id: 'h2',
      title: '重曲',
      artist: '歌手',
      ext: 'flac',
      size: 120000,
      duration: 240,
    );
    final policy = StreamPolicy(
      route: StreamRoute.relay,
      transcodeSupported: true,
    );
    cache.recordPlayback(track, () async => tunnel, policy: policy);
    await _waitFor(() => cache.hasVariant('h2', cacheVariantOrig));
    expect(cache.stats.entryCount, 1);
    expect(cache.hasVariant('h2', cacheVariantLow128), isFalse);
    expect(tunnel.requestHeaders.length, 2);
    expect(tunnel.requestHeaders.first['x-stream-quality'], 'low');
    expect(tunnel.requestHeaders.last['x-stream-quality'], 'orig');
    expect(await File('${tmp.path}/audio_cache/files/h2.low.part').exists(),
        isFalse);
    await cache.clear();
    cache.dispose();
  });

  test('低码率独立配额：min(5GB, max(1GB, 10%×总上限)) 且不超过总上限', () {
    const gb = 1024 * 1024 * 1024;
    expect(lowVariantLimitBytesFor(50 * gb), 5 * gb);
    expect(lowVariantLimitBytesFor(20 * gb), 2 * gb);
    expect(lowVariantLimitBytesFor(10 * gb), 1 * gb);
    expect(lowVariantLimitBytesFor(1 * gb), 1 * gb);
    expect(lowVariantLimitBytesFor(512 * 1024 * 1024), 512 * 1024 * 1024);
    expect(lowVariantLimitBytesFor(0), 0);
  });

  test('淘汰顺序：跨曲目同样先淘汰高码率，低码率独立配额只淘汰 low', () {
    final entries = <String, CacheEntryInfo>{
      'a@low128': const CacheEntryInfo(
        file: 'a.mp3',
        size: 10,
        ext: 'mp3',
        createdAt: 1,
        variant: cacheVariantLow128,
      ),
      'b': const CacheEntryInfo(
        file: 'b.flac',
        size: 100,
        ext: 'flac',
        createdAt: 99,
      ),
    };
    final stats = <String, TrackPlayStat>{
      'a': TrackPlayStat(playCount: 1, lastPlayedAt: 10),
      'b': TrackPlayStat(playCount: 1, lastPlayedAt: 10),
    };
    // 播放统计相同：先淘汰高码率（即使缓存时间更新）
    expect(computeEvictionOrder(entries, stats), ['b', 'a@low128']);
    // 低码率独立配额淘汰只包含 low 变体
    expect(computeLowEvictionOrder(entries, stats), ['a@low128']);
    expect(
      computeLowEvictionOrder(entries, stats, protect: {'a@low128'}),
      isEmpty,
    );
  });

  test('低码率 TTL 清理：仅清理同曲已有原文件且超期未命中的 low', () {
    const day = 24 * 60 * 60 * 1000;
    const now = 100 * day;
    const old = now - lowVariantTtlMs - 1;
    final entries = <String, CacheEntryInfo>{
      't1': const CacheEntryInfo(
        file: 't1.flac',
        size: 100,
        ext: 'flac',
        createdAt: old,
      ),
      't1@low128': const CacheEntryInfo(
        file: 't1 (128K).mp3',
        size: 20,
        ext: 'mp3',
        createdAt: old,
        variant: cacheVariantLow128,
        lastUsedAt: old,
      ),
      't2@low128': const CacheEntryInfo(
        file: 't2 (128K).mp3',
        size: 20,
        ext: 'mp3',
        createdAt: old,
        variant: cacheVariantLow128,
        lastUsedAt: old,
      ),
      't3': const CacheEntryInfo(
        file: 't3.flac',
        size: 100,
        ext: 'flac',
        createdAt: old,
      ),
      't3@low128': CacheEntryInfo(
        file: 't3 (128K).mp3',
        size: 20,
        ext: 'mp3',
        createdAt: old,
        variant: cacheVariantLow128,
        lastUsedAt: now - 1000,
      ),
    };
    expect(computeLowTtlCleanup(entries, nowMs: now), ['t1@low128']);
    expect(
      computeLowTtlCleanup(entries, nowMs: now, protect: {'t1@low128'}),
      isEmpty,
    );
    // lastUsedAt 缺失时回退 createdAt
    final legacy = <String, CacheEntryInfo>{
      'x': const CacheEntryInfo(
        file: 'x.flac',
        size: 1,
        ext: 'flac',
        createdAt: 1,
      ),
      'x@low128': const CacheEntryInfo(
        file: 'x.mp3',
        size: 1,
        ext: 'mp3',
        createdAt: old,
        variant: cacheVariantLow128,
      ),
    };
    expect(computeLowTtlCleanup(legacy, nowMs: now), ['x@low128']);
  });

  test('低码率配额独立执行：超限只淘汰 low，不删高码率原文件', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    const now = 1700000000000;
    await File('${filesDir.path}/a.flac').writeAsBytes(List<int>.filled(200, 1));
    await File('${filesDir.path}/a (128K).mp3')
        .writeAsBytes(List<int>.filled(200, 2));
    await File('${filesDir.path}/b (128K).mp3')
        .writeAsBytes(List<int>.filled(200, 3));
    final index = <String, dynamic>{
      'version': 3,
      'entries': {
        't1': {
          'file': 'a.flac',
          'size': 200,
          'ext': 'flac',
          'created_at': now,
          'variant': 'orig',
          'last_used_at': now,
        },
        't1@low128': {
          'file': 'a (128K).mp3',
          'size': 200,
          'ext': 'mp3',
          'created_at': now,
          'variant': 'low128',
          'last_used_at': now,
        },
        't2@low128': {
          'file': 'b (128K).mp3',
          'size': 200,
          'ext': 'mp3',
          'created_at': now,
          'variant': 'low128',
          'last_used_at': now,
        },
      },
      'stats': {
        't1': {'play_count': 1, 'last_played_at': 100},
        't2': {'play_count': 2, 'last_played_at': 200},
      },
    };
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(index));

    // 总上限 1000 字节（不超），low 独立配额 300 字节（low 共 400 超限）
    final cache = IoAudioCache(
      directory: tmp,
      initialLimitBytes: 1000,
      nowMs: () => now,
      lowLimitResolver: (_) => 300,
    );
    await cache.ensureInitialized();

    expect(cache.hasVariant('t1', cacheVariantOrig), isTrue);
    expect(cache.hasVariant('t1', cacheVariantLow128), isFalse);
    expect(cache.hasVariant('t2', cacheVariantLow128), isTrue);
    expect(cache.stats.usedBytes, 400);
    expect(cache.stats.lowBytes, 200);
    expect(cache.stats.lowLimitBytes, 300);
    expect(cache.stats.trackCount, 2);
    expect(cache.stats.origCount, 1);
    expect(cache.stats.lowCount, 1);
    expect(await File('${filesDir.path}/a.flac').exists(), isTrue);
    expect(await File('${filesDir.path}/a (128K).mp3').exists(), isFalse);
    final saved = jsonDecode(
      await File('${tmp.path}/audio_cache/index.json').readAsString(),
    ) as Map<String, dynamic>;
    expect(saved['version'], 3);
    expect(saved['low_max_bytes'], 300);
    cache.dispose();
  });

  test('低码率 TTL 清理：启动/命中超期未用的 low 被删除，仅 low 的曲目保留', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    const day = 24 * 60 * 60 * 1000;
    const now = 1700000000000;
    final old = now - lowVariantTtlMs - day;
    Future<void> write(String name, int len) =>
        File('${filesDir.path}/$name').writeAsBytes(List<int>.filled(len, 1));
    await write('t1.flac', 100);
    await write('t1 (128K).mp3', 50);
    await write('t2 (128K).mp3', 50);
    await write('t3.flac', 100);
    await write('t3 (128K).mp3', 50);
    await write('t4.flac', 100);
    await write('t4 (128K).mp3', 50);
    final index = <String, dynamic>{
      'version': 3,
      'entries': {
        't1': {
          'file': 't1.flac',
          'size': 100,
          'ext': 'flac',
          'created_at': old,
          'variant': 'orig',
        },
        't1@low128': {
          'file': 't1 (128K).mp3',
          'size': 50,
          'ext': 'mp3',
          'created_at': old,
          'variant': 'low128',
          'last_used_at': old,
        },
        't2@low128': {
          'file': 't2 (128K).mp3',
          'size': 50,
          'ext': 'mp3',
          'created_at': old,
          'variant': 'low128',
          'last_used_at': old,
        },
        't3': {
          'file': 't3.flac',
          'size': 100,
          'ext': 'flac',
          'created_at': old,
          'variant': 'orig',
        },
        't3@low128': {
          'file': 't3 (128K).mp3',
          'size': 50,
          'ext': 'mp3',
          'created_at': old,
          'variant': 'low128',
          'last_used_at': now - 1000,
        },
        't4': {
          'file': 't4.flac',
          'size': 100,
          'ext': 'flac',
          'created_at': old,
          'variant': 'orig',
        },
        't4@low128': {
          'file': 't4 (128K).mp3',
          'size': 50,
          'ext': 'mp3',
          'created_at': old,
          'variant': 'low128',
          'last_used_at': old,
        },
      },
      'stats': <String, dynamic>{},
    };
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(index));

    final cache = IoAudioCache(directory: tmp, nowMs: () => now);
    cache.setNowPlaying('t4');
    await cache.ensureInitialized();

    expect(cache.hasVariant('t1', cacheVariantOrig), isTrue);
    expect(cache.hasVariant('t1', cacheVariantLow128), isFalse);
    expect(cache.hasVariant('t2', cacheVariantLow128), isTrue);
    expect(cache.hasVariant('t3', cacheVariantLow128), isTrue);
    expect(cache.hasVariant('t4', cacheVariantLow128), isTrue);
    expect(cache.stats.trackCount, 4);
    expect(cache.stats.origCount, 3);
    expect(cache.stats.lowCount, 3);
    expect(await File('${filesDir.path}/t1 (128K).mp3').exists(), isFalse);
    cache.dispose();
  });

  test('预取下一首：先低后高双缓存、预取请求头与不写播放统计', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final cache = IoAudioCache(directory: tmp);
    await cache.ensureInitialized();
    final lowData = List<int>.filled(100000, 4);
    final origData = List<int>.filled(200000, 8);
    final tunnel = _FakeTunnel(
      origData,
      lowData: lowData,
      contentType: 'audio/flac',
    );
    const track = Track(
      id: 'n1',
      title: '下一首',
      artist: '歌手',
      ext: 'flac',
      size: 200000,
      duration: 240,
    );
    final policy = StreamPolicy(
      route: StreamRoute.relay,
      transcodeSupported: true,
    );
    await cache.prefetchUpcoming([track], () async => tunnel, policy: policy);
    await _waitFor(() =>
        cache.hasVariant('n1', cacheVariantLow128) &&
        cache.hasVariant('n1', cacheVariantOrig));

    expect(tunnel.requestHeaders.first['x-stream-quality'], 'low');
    expect(tunnel.ranges.first, 'bytes=0-262143');
    for (final headers in tunnel.requestHeaders) {
      expect(headers['x-stream-mode'], 'relay');
      expect(headers['priority'], 'background');
      if (headers['x-stream-quality'] == 'low') {
        expect(headers['flow-window'], '65536');
      } else {
        expect(headers['x-stream-quality'], 'orig');
        expect(headers.containsKey('flow-window'), isFalse);
      }
    }
    expect(cache.stats.trackCount, 1);
    expect(cache.stats.entryCount, 2);
    // 预取不写播放统计
    final saved = jsonDecode(
      await File('${tmp.path}/audio_cache/index.json').readAsString(),
    ) as Map<String, dynamic>;
    expect((saved['stats'] as Map).containsKey('n1'), isFalse);
    // 已缓存的曲目再次预取不会重复下载
    final requestsBefore = tunnel.requestHeaders.length;
    await cache.prefetchUpcoming([track], () async => tunnel, policy: policy);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(tunnel.requestHeaders.length, requestsBefore);
    cache.dispose();
  });

  test('预取下一首：clearPrefetch 取消排队与进行中的预取', () async {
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
      List<int>.filled(1200000, 1),
      lowData: List<int>.filled(1200000, 2),
      contentType: 'audio/flac',
      requestDelay: const Duration(milliseconds: 100),
    );
    const track = Track(
      id: 'c1',
      title: '取消',
      artist: '歌手',
      ext: 'flac',
      size: 1200000,
      duration: 240,
    );
    final policy = StreamPolicy(
      route: StreamRoute.relay,
      transcodeSupported: true,
    );
    await cache.prefetchUpcoming([track], () async => tunnel, policy: policy);
    await _waitFor(() => tunnel.requestHeaders.isNotEmpty);
    cache.clearPrefetch();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(cache.stats.entryCount, 0);
    expect(tunnel.requestHeaders.length, 1);
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    final leftovers = (await filesDir.list().toList())
        .whereType<File>()
        .where((f) => f.path.endsWith('.part'))
        .toList();
    expect(leftovers, isEmpty);
    cache.dispose();
  });

  test('预取下一首：切歌时保留成为当前播放曲目的预取任务并替换旧下一首', () async {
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
      List<int>.filled(1000, 1),
      lowData: List<int>.filled(1000, 2),
      contentType: 'audio/flac',
      requestDelay: const Duration(milliseconds: 20),
    );
    const trackA = Track(
      id: 'a',
      title: '甲',
      artist: '歌手',
      ext: 'flac',
      size: 1000,
      duration: 240,
    );
    const trackB = Track(
      id: 'b',
      title: '乙',
      artist: '歌手',
      ext: 'flac',
      size: 1000,
      duration: 240,
    );
    final policy = StreamPolicy(
      route: StreamRoute.relay,
      transcodeSupported: true,
    );
    await cache.prefetchUpcoming([trackA], () async => tunnel, policy: policy);
    await _waitFor(() => tunnel.requestHeaders.isNotEmpty);
    // 用户切到 A（A 成为当前曲目），下一首变为 B
    cache.setNowPlaying('a');
    await cache.prefetchUpcoming([trackB], () async => tunnel, policy: policy);
    await _waitFor(() =>
        cache.hasVariant('a', cacheVariantLow128) &&
        cache.hasVariant('a', cacheVariantOrig) &&
        cache.hasVariant('b', cacheVariantLow128) &&
        cache.hasVariant('b', cacheVariantOrig));
    expect(cache.stats.trackCount, 2);
    expect(cache.stats.entryCount, 4);
    cache.dispose();
  });

  test('预取下一首：缓存占用达到 95% 时跳过预取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final tmp = await Directory.systemTemp.createTemp('audio_cache_test_');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final filesDir = Directory('${tmp.path}/audio_cache/files');
    await filesDir.create(recursive: true);
    await File('${filesDir.path}/old.mp3')
        .writeAsBytes(List<int>.filled(96, 1));
    final index = <String, dynamic>{
      'version': 3,
      'entries': {
        'old': {
          'file': 'old.mp3',
          'size': 96,
          'ext': 'mp3',
          'created_at': 1,
          'variant': 'orig',
        },
      },
      'stats': <String, dynamic>{},
    };
    await File('${tmp.path}/audio_cache/index.json')
        .writeAsString(jsonEncode(index));
    final cache = IoAudioCache(directory: tmp, initialLimitBytes: 100);
    await cache.ensureInitialized();
    final tunnel = _FakeTunnel(List<int>.filled(20, 3));
    const track = Track(
      id: 'skip',
      title: '跳',
      artist: '歌手',
      ext: 'mp3',
      size: 20,
      duration: 200,
    );
    await cache.prefetchUpcoming([track], () async => tunnel);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(tunnel.requestHeaders, isEmpty);
    expect(cache.hasVariant('skip', cacheVariantOrig), isFalse);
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
///
/// 传入 [lowData] 时按请求头 `x-stream-quality: low` 区分低码率与原文件响应，
/// 否则所有请求返回同一份 [data]。
class _FakeTunnel extends TunnelClient {
  _FakeTunnel(
    this.data, {
    this.lowData,
    this.ignoreRange = false,
    this.omitLength = false,
    this.truncateTo,
    this.variant,
    this.contentType,
    this.requestDelay = Duration.zero,
  });

  final List<int> data;
  final List<int>? lowData;
  final bool ignoreRange;
  final bool omitLength;
  final int? truncateTo;
  final String? variant;
  final String? contentType;
  final Duration requestDelay;
  final List<String> ranges = <String>[];
  final List<String> paths = <String>[];
  final List<Map<String, String>> requestHeaders = <Map<String, String>>[];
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
    paths.add(path);
    requestHeaders.add(<String, String>{...?headers});
    if (requestDelay > Duration.zero) {
      await Future<void>.delayed(requestDelay);
    }
    final wantsLow = lowData != null && headers?['x-stream-quality'] == 'low';
    final payload = wantsLow ? lowData! : data;
    final responseVariant = lowData != null
        ? (wantsLow ? 'low' : 'orig')
        : variant;
    final responseContentType =
        lowData != null ? (wantsLow ? 'audio/mpeg' : contentType) : contentType;
    final state = TunnelStreamState(_nextId++);
    final total = payload.length;
    var status = 200;
    var sliceStart = 0;
    var sliceEnd = total - 1;
    final responseHeaders = <String, String>{};
    if (responseVariant != null) {
      responseHeaders['x-stream-variant'] = responseVariant;
    }
    if (responseContentType != null) {
      responseHeaders['content-type'] = responseContentType;
    }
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
        final slice = payload.sublist(sliceStart, sliceEnd + 1);
        final limit = truncateTo != null && truncateTo! < slice.length
            ? truncateTo!
            : slice.length;
        for (var i = 0; i < limit; i += 16384) {
          if (state.controller.isClosed) return;
          final end = i + 16384 < limit ? i + 16384 : limit;
          state.controller.add(Uint8List.fromList(slice.sublist(i, end)));
        }
      }
      if (!state.controller.isClosed) await state.controller.close();
    }());
    return response;
  }
}
