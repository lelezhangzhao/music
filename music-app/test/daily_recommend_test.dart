import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/api_client.dart';
import 'package:music_app/services/app_controller.dart';
import 'package:music_app/services/daily_recommend.dart';
import 'package:music_app/services/playback_history.dart';
import 'package:shared_preferences/shared_preferences.dart';

Track _track(
  String id, {
  String lang = '',
  String category = '',
  String genre = '',
  String artist = '',
  List<String> artists = const [],
  List<String> tags = const [],
  List<String> userTags = const [],
  int year = 0,
}) =>
    Track(
      id: id,
      title: '歌$id',
      artist: artist,
      ext: 'mp3',
      lang: lang,
      category: category,
      genre: genre,
      artists: artists,
      tags: tags,
      userTags: userTags,
      year: year,
    );

PlaybackHistoryEntry _entry(Track track, {int index = 0}) =>
    PlaybackHistoryEntry(
      track: track,
      playedAt: DateTime(2026, 12, 18, 12).subtract(Duration(minutes: index)),
    );

List<Track> _tracks(int count, {String prefix = 't'}) => [
      for (var i = 0; i < count; i++) _track('$prefix$i'),
    ];

DailyRecommendResult _result(String date, List<Track> tracks) =>
    DailyRecommendResult(date: date, tracks: tracks, total: tracks.length);

class _FetchCall {
  _FetchCall({
    required this.date,
    required this.profile,
    required this.excludeIds,
    required this.limit,
  });

  final String date;
  final Map<String, dynamic> profile;
  final List<String> excludeIds;
  final int limit;
}

DailyRecommendFetcher _recordingFetch(
  List<_FetchCall> calls,
  DailyRecommendResult Function(_FetchCall call) responder,
) {
  return ({
    required String date,
    required Map<String, dynamic> profile,
    required List<String> excludeIds,
    required int limit,
  }) async {
    final call = _FetchCall(
      date: date,
      profile: profile,
      excludeIds: excludeIds,
      limit: limit,
    );
    calls.add(call);
    return responder(call);
  };
}

DailyRecommendFetcher _throwingFetch(Object error, {List<_FetchCall>? calls}) {
  return ({
    required String date,
    required Map<String, dynamic> profile,
    required List<String> excludeIds,
    required int limit,
  }) async {
    calls?.add(_FetchCall(
      date: date,
      profile: profile,
      excludeIds: excludeIds,
      limit: limit,
    ));
    throw error;
  };
}

Future<SharedPreferences> _prefs(Map<String, Object> initial) async {
  SharedPreferences.setMockInitialValues(initial);
  return SharedPreferences.getInstance();
}

String _cacheJson({
  required String date,
  required List<Track> tracks,
  Map<String, List<String>> recentDates = const {},
}) {
  return jsonEncode({
    'date': date,
    'generated_at': 1,
    'tracks': tracks.map((t) => t.toJson()).toList(),
    'recent_dates': recentDates,
  });
}

const String _defaultBaseUrl = 'http://127.0.0.1:8080';
const String _defaultUser = 'alice';

String get _defaultKey => dailyRecommendCacheKey(_defaultBaseUrl, _defaultUser);

DailyRecommendService _service({
  required SharedPreferences prefs,
  required DailyRecommendFetcher fetch,
  TasteProfile Function()? profileProvider,
  DateTime Function()? now,
  String baseUrl = _defaultBaseUrl,
  String user = _defaultUser,
  int limit = kDailyRecommendLimit,
}) {
  return DailyRecommendService(
    prefs: prefs,
    baseUrl: baseUrl,
    user: user,
    fetch: fetch,
    profileProvider: profileProvider ?? () => const TasteProfile(),
    now: now ?? () => DateTime(2026, 12, 18, 9),
    limit: limit,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('常量与工具函数', () {
    test('historyTasteWeight 公式 1/(1+index/20) 且随下标递减', () {
      expect(historyTasteWeight(0), 1.0);
      expect(historyTasteWeight(20), 0.5);
      expect(historyTasteWeight(20), 1 / (1 + 20 / kTasteHistoryDecay));
      expect(historyTasteWeight(50), closeTo(1 / (1 + 50 / 20), 1e-12));
      expect(historyTasteWeight(99), closeTo(1 / (1 + 99 / 20), 1e-12));
      for (var i = 1; i < 100; i++) {
        expect(historyTasteWeight(i), lessThan(historyTasteWeight(i - 1)));
      }
    });

    test('dailyDateKey 补零输出 yyyy-MM-dd', () {
      expect(dailyDateKey(DateTime(2026, 1, 5, 23, 59)), '2026-01-05');
      expect(dailyDateKey(DateTime(2026, 12, 18)), '2026-12-18');
      expect(dailyDateKey(DateTime(987, 3, 4)), '0987-03-04');
    });

    test('dailyRecommendCacheKey 与 favorites 同风格且按 baseUrl/user 隔离', () {
      expect(
        dailyRecommendCacheKey(_defaultBaseUrl, _defaultUser),
        'daily_recommend_v2::http://127.0.0.1:8080::alice',
      );
      expect(
        dailyRecommendCacheKey('http://a', 'alice'),
        isNot(dailyRecommendCacheKey('http://b', 'alice')),
      );
      expect(
        dailyRecommendCacheKey('http://a', 'alice'),
        isNot(dailyRecommendCacheKey('http://a', 'bob')),
      );
    });
  });

  group('buildTasteProfile', () {
    test('history[0] 的贡献大于 history[50]（权重随下标衰减）', () {
      final history = <PlaybackHistoryEntry>[
        _entry(_track('h0', lang: '甲'), index: 0),
        for (var i = 1; i < 50; i++)
          _entry(_track('h$i', lang: '中'), index: i),
        _entry(_track('h50', lang: '乙'), index: 50),
      ];
      final profile = buildTasteProfile(history, const []);
      expect(profile.langs['甲'], 1.0);
      expect(profile.langs['乙'], 0.2857);
      expect(profile.langs['甲']!, greaterThan(profile.langs['乙']!));
      expect(profile.langs['乙'], closeTo(historyTasteWeight(50), 1e-4));
    });

    test('6 个维度系数逐一断言（单条历史权重 1.0）', () {
      final track = _track(
        'a',
        lang: '华语',
        category: '华语',
        genre: 'Blues',
        artists: ['周杰伦'],
        tags: ['纯音乐'],
        year: 2005,
      );
      final profile = buildTasteProfile([_entry(track)], const []);
      expect(kTasteLangWeight, 1.0);
      expect(kTasteTagsWeight, 1.0);
      expect(kTasteArtistsWeight, 0.5);
      expect(kTasteCategoryWeight, 0.4);
      expect(kTasteGenreWeight, 0.3);
      expect(kTasteDecadeWeight, 0.2);
      expect(profile.langs['华语'], 1.0);
      expect(profile.tags['纯音乐'], 1.0);
      expect(profile.artists['周杰伦'], 0.5);
      expect(profile.categories['华语'], 0.4);
      expect(profile.genres['Blues'], 0.3);
      expect(profile.decades['2000'], 0.2);
      expect(profile.isEmpty, isFalse);
    });

    test('收藏权重 = 维度系数 × 2.0，同曲同时在历史与收藏时各自累加', () {
      final track = _track(
        'f',
        lang: '华语',
        category: '华语',
        genre: 'Blues',
        artists: ['周杰伦'],
        tags: ['纯音乐'],
        userTags: ['儿歌'],
        year: 2012,
      );
      final favOnly = buildTasteProfile(const [], [track]);
      expect(favOnly.langs['华语'], 2.0);
      expect(favOnly.tags['纯音乐'], 2.0);
      expect(favOnly.tags['儿歌'], 2.0);
      expect(favOnly.artists['周杰伦'], 1.0);
      expect(favOnly.categories['华语'], 0.8);
      expect(favOnly.genres['Blues'], 0.6);
      expect(favOnly.decades['2010'], 0.4);

      final both = buildTasteProfile([_entry(track)], [track]);
      expect(both.langs['华语'], 3.0);
      expect(both.tags['纯音乐'], 3.0);
      expect(both.artists['周杰伦'], 1.5);
      expect(both.categories['华语'], 1.2);
    });

    test('tags 与 userTags 并集去重同等计入，空白 key 忽略', () {
      final track = Track(
        id: 'u',
        title: 'U',
        artist: '',
        ext: 'mp3',
        tags: const ['纯音乐', ' 儿歌 ', '', '   ', '纯音乐'],
        userTags: const ['儿歌', '新标签', ' 纯音乐 '],
      );
      final profile = buildTasteProfile(const [], [track]);
      expect(profile.tags.keys.toSet(), {'纯音乐', '儿歌', '新标签'});
      expect(profile.tags['纯音乐'], 2.0);
      expect(profile.tags['儿歌'], 2.0);
      expect(profile.tags['新标签'], 2.0);
    });

    test('artists 去空白去重，为空时回退 track.artist', () {
      final withArtists = _track(
        'a',
        artists: [' 周杰伦 ', '周杰伦', '', '  '],
        artist: '忽略我',
      );
      final profile = buildTasteProfile(const [], [withArtists]);
      expect(profile.artists.keys.toList(), ['周杰伦']);
      expect(profile.artists['周杰伦'], 1.0);

      final fallback = buildTasteProfile(const [], [_track('b', artist: ' 林俊杰 ')]);
      expect(fallback.artists.keys.toList(), ['林俊杰']);
      expect(fallback.artists['林俊杰'], 1.0);

      final none = buildTasteProfile(const [], [_track('c', artist: '  ')]);
      expect(none.artists, isEmpty);
    });

    test('decade：year < 1900 忽略，按十年取整', () {
      final profile = buildTasteProfile(const [], [
        _track('a', year: 1899),
        _track('b', year: 1900),
        _track('c', year: 2005),
        _track('d', year: 2009),
        _track('e', year: 0),
      ]);
      expect(profile.decades.keys.toSet(), {'1900', '2000'});
      expect(profile.decades['1900'], 0.4);
      expect(profile.decades['2000'], 0.8);
    });

    test('空历史且空收藏 → isEmpty 且 toJson 含 6 个空 map', () {
      final empty = buildTasteProfile(const [], const <Track>[]);
      expect(empty.isEmpty, isTrue);
      final json = empty.toJson();
      expect(json.keys.toList(), [
        'langs',
        'categories',
        'genres',
        'tags',
        'artists',
        'decades',
      ]);
      for (final value in json.values) {
        expect(value, isEmpty);
      }
      expect(const TasteProfile().isEmpty, isTrue);
      expect(const TasteProfile().toJson().length, 6);

      final nonEmpty = buildTasteProfile(const [], [_track('a', lang: '华语')]);
      expect(nonEmpty.isEmpty, isFalse);
      expect(nonEmpty.toJson().length, 6);
    });

    test('每维最多保留 50 项（按值降序），可配置 maxPerDimension', () {
      final history = <PlaybackHistoryEntry>[
        for (var i = 0; i < 80; i++)
          _entry(
            _track('h$i', lang: 'l${i.toString().padLeft(3, '0')}'),
            index: i,
          ),
      ];
      final profile = buildTasteProfile(history, const []);
      expect(profile.langs.length, kTasteProfileTopN);
      expect(profile.langs.containsKey('l000'), isTrue);
      expect(profile.langs.containsKey('l049'), isTrue);
      expect(profile.langs.containsKey('l050'), isFalse);
      expect(profile.langs['l000'], 1.0);

      final limited = buildTasteProfile(history, const [], maxPerDimension: 3);
      expect(limited.langs.keys.toList(), ['l000', 'l001', 'l002']);

      final none = buildTasteProfile(history, const [], maxPerDimension: 0);
      expect(none.langs, isEmpty);
      expect(none.isEmpty, isTrue);
    });

    test('同值时按 key 升序截断，值四舍五入到 4 位小数', () {
      final favorites = [
        for (final key in ['b', 'a', 'c']) _track(key, lang: key),
      ];
      final tied = buildTasteProfile(const [], favorites, maxPerDimension: 2);
      expect(tied.langs.keys.toList(), ['a', 'b']);

      final history = <PlaybackHistoryEntry>[
        for (var i = 0; i < 3; i++) _entry(_track('x$i', lang: 'x$i'), index: i),
        _entry(_track('r', lang: '华语'), index: 3),
      ];
      final rounded = buildTasteProfile(history, const []);
      // index 3：1 / (1 + 3 / 20) = 0.869565... → 0.8696
      expect(rounded.langs['华语'], 0.8696);
      for (final value in rounded.langs.values) {
        expect((value * 10000).round() / 10000, value);
      }
    });

    test('toJson 恒含 6 键且值保留 4 位小数', () {
      const profile = TasteProfile(
        langs: {'华语': 1.23456},
        categories: {},
        genres: {},
        tags: {'纯音乐': 0.3},
      );
      final json = profile.toJson();
      expect(json.keys.toSet(), {
        'langs',
        'categories',
        'genres',
        'tags',
        'artists',
        'decades',
      });
      expect((json['langs'] as Map)['华语'], 1.2346);
      expect((json['tags'] as Map)['纯音乐'], 0.3);
      expect(json['artists'], isEmpty);
      expect(json['decades'], isEmpty);
    });
  });

  group('DailyRecommendService 缓存与状态机', () {
    test('首次 load 调 fetch 并写缓存；同日再次 load 命中缓存不请求', () async {
      final prefs = await _prefs(<String, Object>{});
      final now = DateTime(2026, 12, 18, 9, 30);
      final calls = <_FetchCall>[];
      final dayTracks = _tracks(30, prefix: 'a');
      final service = _service(
        prefs: prefs,
        now: () => now,
        fetch: _recordingFetch(calls, (call) => _result(call.date, dayTracks)),
      );
      expect(service.cacheKey, _defaultKey);

      final first = await service.load();
      expect(calls, hasLength(1));
      expect(calls.single.date, '2026-12-18');
      expect(calls.single.limit, kDailyRecommendLimit);
      expect(calls.single.excludeIds, isEmpty);
      expect(calls.single.profile.keys.toSet(), {
        'langs',
        'categories',
        'genres',
        'tags',
        'artists',
        'decades',
      });
      expect(first.date, '2026-12-18');
      expect(first.stale, isFalse);
      expect(first.coldStart, isTrue);
      expect(
        first.tracks.map((t) => t.id).toList(),
        dayTracks.map((t) => t.id).toList(),
      );

      final raw = prefs.getString(service.cacheKey);
      expect(raw, isNotNull);
      final decoded = jsonDecode(raw!) as Map<String, dynamic>;
      expect(decoded['date'], '2026-12-18');
      expect(decoded['generated_at'], now.millisecondsSinceEpoch);
      expect(decoded['tracks'], hasLength(30));
      expect(decoded['recent_dates'], {
        '2026-12-18': dayTracks.map((t) => t.id).toList(),
      });

      final second = await service.load();
      expect(calls, hasLength(1));
      expect(second.date, '2026-12-18');
      expect(second.stale, isFalse);
      expect(
        second.tracks.map((t) => t.id).toList(),
        dayTracks.map((t) => t.id).toList(),
      );
    });

    test('跨天后重新 fetch，excludeIds 恰为前一天 30 个 id', () async {
      final prefs = await _prefs(<String, Object>{});
      var now = DateTime(2026, 12, 18, 9);
      final calls = <_FetchCall>[];
      final tracksA = _tracks(30, prefix: 'a');
      final tracksB = _tracks(30, prefix: 'b');
      final service = _service(
        prefs: prefs,
        now: () => now,
        fetch: _recordingFetch(
          calls,
          (call) => _result(
            call.date,
            call.date == '2026-12-18' ? tracksA : tracksB,
          ),
        ),
      );

      await service.load();
      expect(calls, hasLength(1));

      now = DateTime(2026, 12, 19, 0, 1);
      final state = await service.load();
      expect(calls, hasLength(2));
      expect(calls[1].date, '2026-12-19');
      expect(calls[1].excludeIds, tracksA.map((t) => t.id).toList());
      expect(state.date, '2026-12-19');
      expect(state.stale, isFalse);
      expect(
        state.tracks.map((t) => t.id).toList(),
        tracksB.map((t) => t.id).toList(),
      );
    });

    test('excludeIds：多日期按旧→新拼接、去重保留首次出现、忽略 today', () async {
      final prefs = await _prefs({
        _defaultKey: _cacheJson(
          date: '2026-12-17',
          tracks: _tracks(2, prefix: 'old'),
          recentDates: {
            '2026-12-18': ['today1'],
            '2026-12-17': ['x', 'y'],
            '2026-12-15': ['a', 'b'],
            '2026-12-16': ['y', 'c'],
          },
        ),
      });
      final calls = <_FetchCall>[];
      final service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _recordingFetch(calls, (call) => _result(call.date, _tracks(30))),
      );

      final state = await service.load();
      expect(calls, hasLength(1));
      expect(calls.single.excludeIds, ['a', 'b', 'y', 'c', 'x']);
      expect(state.date, '2026-12-18');
      expect(state.stale, isFalse);

      // 成功写缓存：复制原 recent_dates、移除 today 旧值并写入新 id
      final decoded =
          jsonDecode(prefs.getString(_defaultKey)!) as Map<String, dynamic>;
      final recent = (decoded['recent_dates'] as Map).cast<String, dynamic>();
      expect(recent.keys.toSet(), {
        '2026-12-15',
        '2026-12-16',
        '2026-12-17',
        '2026-12-18',
      });
      expect(recent['2026-12-18'], _tracks(30).map((t) => t.id).toList());
      expect(recent['2026-12-15'], ['a', 'b']);
    });

    test('excludeIds 只取最近 7 个日期（升序最后 7 个）', () async {
      final recent = <String, List<String>>{
        for (var day = 1; day <= 10; day++)
          '2026-12-${day.toString().padLeft(2, '0')}': ['d$day'],
      };
      final prefs = await _prefs({
        _defaultKey: _cacheJson(
          date: '2026-12-10',
          tracks: _tracks(2, prefix: 'old'),
          recentDates: recent,
        ),
      });
      final calls = <_FetchCall>[];
      final service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _recordingFetch(calls, (call) => _result(call.date, _tracks(30))),
      );

      await service.load();
      expect(calls.single.excludeIds, [
        'd4',
        'd5',
        'd6',
        'd7',
        'd8',
        'd9',
        'd10',
      ]);
    });

    test('连续 8 天 load 后 recent_dates 只保留最近 7 个日期', () async {
      final prefs = await _prefs(<String, Object>{});
      var now = DateTime(2026, 12, 18, 8);
      final calls = <_FetchCall>[];
      final service = _service(
        prefs: prefs,
        now: () => now,
        fetch: _recordingFetch(
          calls,
          (call) => _result(
            call.date,
            [for (var i = 0; i < 30; i++) _track('${call.date}-$i')],
          ),
        ),
      );

      for (var day = 18; day <= 25; day++) {
        now = DateTime(2026, 12, day, 8);
        final state = await service.load();
        expect(state.date, dailyDateKey(now));
      }
      expect(calls, hasLength(8));
      // 第 8 天（12-25）的 exclude 来自 12-18..12-24 共 7 天、210 个 id，旧→新
      expect(calls.last.excludeIds, hasLength(210));
      expect(calls.last.excludeIds.first, '2026-12-18-0');
      expect(calls.last.excludeIds.last, '2026-12-24-29');

      final decoded =
          jsonDecode(prefs.getString(service.cacheKey)!) as Map<String, dynamic>;
      final recent = (decoded['recent_dates'] as Map).cast<String, dynamic>();
      final dates = recent.keys.toList()..sort();
      expect(dates, [
        '2026-12-19',
        '2026-12-20',
        '2026-12-21',
        '2026-12-22',
        '2026-12-23',
        '2026-12-24',
        '2026-12-25',
      ]);
      expect(decoded['date'], '2026-12-25');
    });

    test('fetch 抛错且无缓存 → 原样抛出且不写缓存', () async {
      final prefs = await _prefs(<String, Object>{});
      final boom = StateError('网络不可用');
      final service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _throwingFetch(boom),
      );
      await expectLater(service.load(), throwsA(same(boom)));
      expect(prefs.getString(service.cacheKey), isNull);
    });

    test('fetch 抛错但有旧缓存 → 返回旧 tracks、stale=true、旧日期且不写缓存', () async {
      final oldTracks = _tracks(3, prefix: 'old');
      final raw = _cacheJson(
        date: '2026-12-17',
        tracks: oldTracks,
        recentDates: {
          '2026-12-17': ['old0', 'old1', 'old2'],
        },
      );
      final prefs = await _prefs({_defaultKey: raw});
      final service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        profileProvider: () => const TasteProfile(langs: {'华语': 1.0}),
        fetch: _throwingFetch(StateError('boom')),
      );

      final state = await service.load();
      expect(state.stale, isTrue);
      expect(state.date, '2026-12-17');
      expect(state.coldStart, isFalse);
      expect(
        state.tracks.map((t) => t.id).toList(),
        ['old0', 'old1', 'old2'],
      );
      expect(prefs.getString(_defaultKey), raw);
    });

    test('损坏缓存（JSON 非法 / 非 Map / date 非 10 位 / tracks 无效）视为无缓存并重新 fetch', () async {
      final cases = <String>[
        'not-json{',
        jsonEncode(['list']),
        jsonEncode({'date': '2026-12-17', 'tracks': 'bad'}),
        jsonEncode({'date': '2026-12-17', 'tracks': []}),
        jsonEncode({
          'date': '2026-1-7',
          'tracks': _tracks(2).map((t) => t.toJson()).toList(),
        }),
        jsonEncode({
          'date': '2026-12-17',
          'tracks': [
            'not-map',
            {'id': 'x', 'size': 'oops'},
          ],
        }),
      ];
      for (final raw in cases) {
        final prefs = await _prefs({_defaultKey: raw});
        final calls = <_FetchCall>[];
        final service = _service(
          prefs: prefs,
          now: () => DateTime(2026, 12, 18, 10),
          fetch: _recordingFetch(
            calls,
            (call) => _result(call.date, _tracks(30, prefix: 'fresh')),
          ),
        );
        final state = await service.load();
        expect(calls, hasLength(1), reason: 'raw=$raw');
        expect(state.date, '2026-12-18', reason: 'raw=$raw');
        expect(state.stale, isFalse, reason: 'raw=$raw');
        expect(state.tracks, hasLength(30), reason: 'raw=$raw');
      }
    });

    test('缓存容错：跳过损坏 track 条目，忽略非 List/非 String 的 recent_dates', () async {
      final raw = jsonEncode({
        'date': '2026-12-17',
        'tracks': [
          _track('ok1').toJson(),
          'bad',
          {'id': 'x', 'size': 'oops'},
          _track('ok2').toJson(),
        ],
        'recent_dates': {
          '2026-12-17': ['a', 42, null],
          '2026-12-16': 'not-list',
        },
      });
      final prefs = await _prefs({_defaultKey: raw});
      final calls = <_FetchCall>[];
      final service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _recordingFetch(calls, (call) => _result(call.date, _tracks(1))),
      );

      final state = await service.load();
      expect(calls, hasLength(1));
      expect(calls.single.excludeIds, ['a']);
      expect(state.date, '2026-12-18');
      expect(state.tracks.map((t) => t.id).toList(), ['t0']);
    });

    test('并发 load 共享同一 Future，fetch 只调用一次', () async {
      final prefs = await _prefs(<String, Object>{});
      final completer = Completer<DailyRecommendResult>();
      var calls = 0;
      final service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: ({
          required String date,
          required Map<String, dynamic> profile,
          required List<String> excludeIds,
          required int limit,
        }) {
          calls++;
          return completer.future;
        },
      );

      final f1 = service.load();
      final f2 = service.load();
      expect(identical(f1, f2), isTrue);
      expect(calls, 1);
      completer.complete(_result('2026-12-18', _tracks(30)));

      final r1 = await f1;
      final r2 = await f2;
      expect(r1.tracks, hasLength(30));
      expect(r2.tracks, hasLength(30));
      expect(calls, 1);
      // 完成后清理在途 Future：同日再次 load 命中缓存，不再请求
      await service.load();
      expect(calls, 1);
    });

    test('失败后清理在途 Future，可再次发起并成功', () async {
      final prefs = await _prefs(<String, Object>{});
      var calls = 0;
      final service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: ({
          required String date,
          required Map<String, dynamic> profile,
          required List<String> excludeIds,
          required int limit,
        }) async {
          calls++;
          if (calls == 1) {
            throw StateError('第一次失败');
          }
          return _result(date, _tracks(30));
        },
      );

      final f1 = service.load();
      final f2 = service.load();
      expect(identical(f1, f2), isTrue);
      await expectLater(f1, throwsA(isA<StateError>()));
      await expectLater(f2, throwsA(isA<StateError>()));
      expect(calls, 1);

      final state = await service.load();
      expect(calls, 2);
      expect(state.date, '2026-12-18');
      expect(state.stale, isFalse);
      expect(state.tracks, hasLength(30));
    });

    test('coldStart 标志随 profileProvider 变化，画像序列化进请求 profile', () async {
      final prefs = await _prefs(<String, Object>{});
      var now = DateTime(2026, 12, 18, 10);
      var profile = const TasteProfile();
      final calls = <_FetchCall>[];
      final service = _service(
        prefs: prefs,
        now: () => now,
        profileProvider: () => profile,
        fetch: _recordingFetch(calls, (call) => _result(call.date, _tracks(30))),
      );

      final first = await service.load();
      expect(first.coldStart, isTrue);
      expect(calls.single.profile, {
        'langs': <String, double>{},
        'categories': <String, double>{},
        'genres': <String, double>{},
        'tags': <String, double>{},
        'artists': <String, double>{},
        'decades': <String, double>{},
      });

      // 命中今日缓存分支也重新计算 coldStart
      profile = const TasteProfile(langs: {'华语': 2.5});
      final second = await service.load();
      expect(calls, hasLength(1));
      expect(second.coldStart, isFalse);

      // 跨天触发请求：profile 以 toJson() 形态传入
      now = DateTime(2026, 12, 19, 10);
      profile = const TasteProfile(
        langs: {'华语': 2.5},
        artists: {'周杰伦': 1.0},
      );
      final third = await service.load();
      expect(calls, hasLength(2));
      expect(third.coldStart, isFalse);
      expect(calls[1].profile, {
        'langs': {'华语': 2.5},
        'categories': <String, double>{},
        'genres': <String, double>{},
        'tags': <String, double>{},
        'artists': {'周杰伦': 1.0},
        'decades': <String, double>{},
      });
    });

    test('不同 baseUrl/user 的缓存 key 不同且互不覆盖', () async {
      final prefs = await _prefs(<String, Object>{});
      final now = DateTime(2026, 12, 18, 10);
      final tracksA = _tracks(3, prefix: 'a');
      final tracksB = _tracks(3, prefix: 'b');
      final callsA = <_FetchCall>[];
      final callsB = <_FetchCall>[];
      final serviceA = _service(
        prefs: prefs,
        baseUrl: 'http://server-a',
        user: 'alice',
        now: () => now,
        fetch: _recordingFetch(callsA, (call) => _result(call.date, tracksA)),
      );
      final serviceB = _service(
        prefs: prefs,
        baseUrl: 'http://server-b',
        user: 'alice',
        now: () => now,
        fetch: _recordingFetch(callsB, (call) => _result(call.date, tracksB)),
      );
      final serviceOtherUser = _service(
        prefs: prefs,
        baseUrl: 'http://server-a',
        user: 'bob',
        now: () => now,
        fetch: _recordingFetch([], (call) => _result(call.date, _tracks(1))),
      );
      expect(serviceA.cacheKey, isNot(serviceB.cacheKey));
      expect(serviceA.cacheKey, isNot(serviceOtherUser.cacheKey));

      final stateA = await serviceA.load();
      final stateB = await serviceB.load();
      expect(stateA.tracks.map((t) => t.id).toList(), tracksA.map((t) => t.id).toList());
      expect(stateB.tracks.map((t) => t.id).toList(), tracksB.map((t) => t.id).toList());
      expect(callsA, hasLength(1));
      expect(callsB, hasLength(1));
      expect(prefs.getString(serviceA.cacheKey), isNotNull);
      expect(prefs.getString(serviceB.cacheKey), isNotNull);

      // 再次进入 A 仍命中 A 自己的缓存（未被 B 覆盖）
      final againA = await serviceA.load();
      expect(callsA, hasLength(1));
      expect(
        againA.tracks.map((t) => t.id).toList(),
        tracksA.map((t) => t.id).toList(),
      );
    });
  });

  group('peekToday', () {
    test('命中今日缓存不 fetch；未命中 / 跨天 / 空 tracks 返回 null', () async {
      // 无缓存
      var prefs = await _prefs(<String, Object>{});
      var calls = <_FetchCall>[];
      var service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _recordingFetch(calls, (call) => _result(call.date, _tracks(30))),
      );
      expect(service.peekToday(), isNull);
      expect(calls, isEmpty);

      // 命中今日缓存
      final todayTracks = _tracks(30, prefix: 'today');
      prefs = await _prefs({
        _defaultKey: _cacheJson(date: '2026-12-18', tracks: todayTracks),
      });
      calls = <_FetchCall>[];
      service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 23, 59),
        profileProvider: () => const TasteProfile(langs: {'华语': 1.0}),
        fetch: _recordingFetch(calls, (call) => _result(call.date, _tracks(30))),
      );
      final hit = service.peekToday();
      expect(hit, isNotNull);
      expect(hit!.date, '2026-12-18');
      expect(hit.stale, isFalse);
      expect(hit.coldStart, isFalse);
      expect(
        hit.tracks.map((t) => t.id).toList(),
        todayTracks.map((t) => t.id).toList(),
      );
      expect(calls, isEmpty);

      // 空 profile（default）→ coldStart=true
      final coldService = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _recordingFetch([], (call) => _result(call.date, _tracks(1))),
      );
      expect(coldService.peekToday()!.coldStart, isTrue);

      // 跨天（缓存日期不是 today）→ null
      final nextDayService = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 19, 0, 5),
        fetch: _recordingFetch([], (call) => _result(call.date, _tracks(1))),
      );
      expect(nextDayService.peekToday(), isNull);

      // 今日但 tracks 为空 → 视为无缓存（_readCache 返回 null）→ null
      prefs = await _prefs({
        _defaultKey: _cacheJson(date: '2026-12-18', tracks: const []),
      });
      service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _recordingFetch([], (call) => _result(call.date, _tracks(1))),
      );
      expect(service.peekToday(), isNull);

      // 损坏 JSON / date 非 10 位 → null，不崩溃
      prefs = await _prefs({_defaultKey: 'not-json{'});
      service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _recordingFetch([], (call) => _result(call.date, _tracks(1))),
      );
      expect(service.peekToday(), isNull);

      prefs = await _prefs({
        _defaultKey: jsonEncode({
          'date': '2026-1-8',
          'tracks': _tracks(2).map((t) => t.toJson()).toList(),
        }),
      });
      service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _recordingFetch([], (call) => _result(call.date, _tracks(1))),
      );
      expect(service.peekToday(), isNull);
    });

    test('peekToday 解析时跳过损坏的 track 条目', () async {
      final prefs = await _prefs({
        _defaultKey: jsonEncode({
          'date': '2026-12-18',
          'tracks': [
            _track('ok1').toJson(),
            'bad',
            {'id': 'x', 'size': 'oops'},
            _track('ok2').toJson(),
          ],
        }),
      });
      final service = _service(
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
        fetch: _recordingFetch([], (call) => _result(call.date, _tracks(1))),
      );
      final hit = service.peekToday();
      expect(hit, isNotNull);
      expect(hit!.tracks.map((t) => t.id).toList(), ['ok1', 'ok2']);
    });
  });

  group('createDailyRecommendService', () {
    test('按 controller 会话拼装 baseUrl/user/profileProvider', () async {
      final prefs = await _prefs(<String, Object>{});
      final controller = AppController()
        ..serverUrl = _defaultBaseUrl
        ..username = _defaultUser;
      controller.favorites['f1'] = _track('f1', lang: '华语');
      final service = createDailyRecommendService(
        controller,
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
      );
      expect(service.cacheKey, _defaultKey);

      // 未登录（api == null）：无缓存时 load 抛出 StateError('尚未登录')
      await expectLater(
        service.load(),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', '尚未登录'),
        ),
      );
      expect(prefs.getString(service.cacheKey), isNull);

      // 注入今日缓存后：peekToday 命中，coldStart 由 controller.favorites 推导
      final cached = _tracks(2, prefix: 'c');
      await prefs.setString(
        _defaultKey,
        _cacheJson(date: '2026-12-18', tracks: cached),
      );
      final hit = service.peekToday();
      expect(hit, isNotNull);
      expect(hit!.coldStart, isFalse);
      expect(hit.tracks.map((t) => t.id).toList(), ['c0', 'c1']);

      // 无收藏、无历史 → coldStart=true
      final emptyController = AppController()
        ..serverUrl = _defaultBaseUrl
        ..username = _defaultUser;
      final emptyService = createDailyRecommendService(
        emptyController,
        prefs: prefs,
        now: () => DateTime(2026, 12, 18, 10),
      );
      expect(emptyService.peekToday()!.coldStart, isTrue);

      // 未登录且无会话信息 → baseUrl/user 为空串
      final bareService = createDailyRecommendService(
        AppController(),
        prefs: prefs,
      );
      expect(bareService.cacheKey, dailyRecommendCacheKey('', ''));
    });
  });
}
