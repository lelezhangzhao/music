import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'api_client.dart';
import 'app_controller.dart';
import 'playback_history.dart';

/// 每日推荐缓存 key 前缀（结构不兼容时升版，旧 key 自然失效）。
const String kDailyRecommendCachePrefix = 'daily_recommend_v2';

DateTime dailyBeijingNow() => DateTime.now().toUtc().add(const Duration(hours: 8));

/// 每日推荐默认条数。
const int kDailyRecommendLimit = 30;

/// recent_dates 保留天数 = exclude 最多天数。
const int kDailyRecommendRecentDays = 7;

/// 画像每维保留的 token 数。
const int kTasteProfileTopN = 50;

/// 画像维度系数。
const double kTasteLangWeight = 1.0;
const double kTasteTagsWeight = 1.0;
const double kTasteArtistsWeight = 0.5;
const double kTasteCategoryWeight = 0.4;
const double kTasteGenreWeight = 0.3;
const double kTasteDecadeWeight = 0.2;

/// 收藏曲目权重。
const double kTasteFavoriteWeight = 2.0;

/// 播放记录排名衰减常量（i = 0 最新）。
const double kTasteHistoryDecay = 20.0;

/// 播放记录第 index 条（0 = 最新）的权重：1 / (1 + index / kTasteHistoryDecay)。
double historyTasteWeight(int index) => 1 / (1 + index / kTasteHistoryDecay);

/// 设备本地日期 yyyy-MM-dd（补零）。
String dailyDateKey(DateTime time) {
  final year = time.year.toString().padLeft(4, '0');
  final month = time.month.toString().padLeft(2, '0');
  final day = time.day.toString().padLeft(2, '0');
  return '$year-$month-$day';
}

/// '$kDailyRecommendCachePrefix::$baseUrl::$user'（与 favorites::$baseUrl::$user 同风格）。
String dailyRecommendCacheKey(String baseUrl, String user) =>
    '$kDailyRecommendCachePrefix::$baseUrl::$user';

double _round4(double value) {
  if (!value.isFinite) return value;
  return (value * 10000).round() / 10000;
}

Map<String, double> _roundMap(Map<String, double> source) => {
      for (final entry in source.entries) entry.key: _round4(entry.value),
    };

/// 听歌风格画像：6 个维度 → (token → 加权分)。
class TasteProfile {
  const TasteProfile({
    this.langs = const {},
    this.categories = const {},
    this.genres = const {},
    this.tags = const {},
    this.artists = const {},
    this.decades = const {},
  });

  final Map<String, double> langs;
  final Map<String, double> categories;
  final Map<String, double> genres;
  final Map<String, double> tags;
  final Map<String, double> artists;
  final Map<String, double> decades;

  /// 6 个 map 均无 > 0 的值时为 true。
  bool get isEmpty =>
      !langs.values.any((v) => v > 0) &&
      !categories.values.any((v) => v > 0) &&
      !genres.values.any((v) => v > 0) &&
      !tags.values.any((v) => v > 0) &&
      !artists.values.any((v) => v > 0) &&
      !decades.values.any((v) => v > 0);

  /// 恒含 6 个键（空维为 {}）；值保留 4 位小数。
  Map<String, dynamic> toJson() => {
        'langs': _roundMap(langs),
        'categories': _roundMap(categories),
        'genres': _roundMap(genres),
        'tags': _roundMap(tags),
        'artists': _roundMap(artists),
        'decades': _roundMap(decades),
      };
}

/// 纯函数（与首页当前筛选无关）：history 下标 0 = 最新；favorites 每条权重 2.0；
/// 同一首同时在 history 与 favorites 时各自独立累加。
TasteProfile buildTasteProfile(
  List<PlaybackHistoryEntry> history,
  Iterable<Track> favorites, {
  int maxPerDimension = kTasteProfileTopN,
}) {
  final langs = <String, double>{};
  final categories = <String, double>{};
  final genres = <String, double>{};
  final tags = <String, double>{};
  final artists = <String, double>{};
  final decades = <String, double>{};

  void addSingle(Map<String, double> target, String rawKey, double value) {
    final key = rawKey.trim();
    if (key.isEmpty) return;
    target[key] = (target[key] ?? 0) + value;
  }

  void addTrack(Track track, double weight) {
    if (weight <= 0) return;
    addSingle(langs, track.lang, weight * kTasteLangWeight);
    for (final tag in _unionKeys(track.tags, track.userTags)) {
      addSingle(tags, tag, weight * kTasteTagsWeight);
    }
    for (final artist in _artistKeys(track)) {
      addSingle(artists, artist, weight * kTasteArtistsWeight);
    }
    addSingle(categories, track.category, weight * kTasteCategoryWeight);
    addSingle(genres, track.genre, weight * kTasteGenreWeight);
    if (track.year >= 1900) {
      addSingle(
        decades,
        '${(track.year ~/ 10) * 10}',
        weight * kTasteDecadeWeight,
      );
    }
  }

  for (var i = 0; i < history.length; i++) {
    addTrack(history[i].track, historyTasteWeight(i));
  }
  for (final track in favorites) {
    addTrack(track, kTasteFavoriteWeight);
  }

  return TasteProfile(
    langs: _finalizeTasteMap(langs, maxPerDimension),
    categories: _finalizeTasteMap(categories, maxPerDimension),
    genres: _finalizeTasteMap(genres, maxPerDimension),
    tags: _finalizeTasteMap(tags, maxPerDimension),
    artists: _finalizeTasteMap(artists, maxPerDimension),
    decades: _finalizeTasteMap(decades, maxPerDimension),
  );
}

Set<String> _unionKeys(Iterable<String> first, Iterable<String> second) {
  final keys = <String>{};
  for (final raw in first) {
    final key = raw.trim();
    if (key.isNotEmpty) keys.add(key);
  }
  for (final raw in second) {
    final key = raw.trim();
    if (key.isNotEmpty) keys.add(key);
  }
  return keys;
}

List<String> _artistKeys(Track track) {
  final keys = <String>[];
  final seen = <String>{};
  for (final raw in track.artists) {
    final key = raw.trim();
    if (key.isNotEmpty && seen.add(key)) keys.add(key);
  }
  if (keys.isEmpty) {
    final fallback = track.artist.trim();
    if (fallback.isNotEmpty) keys.add(fallback);
  }
  return keys;
}

Map<String, double> _finalizeTasteMap(
  Map<String, double> raw,
  int maxPerDimension,
) {
  final entries = <MapEntry<String, double>>[];
  raw.forEach((key, value) {
    final rounded = _round4(value);
    if (rounded > 0) entries.add(MapEntry(key, rounded));
  });
  entries.sort((a, b) {
    final byValue = b.value.compareTo(a.value);
    if (byValue != 0) return byValue;
    return a.key.compareTo(b.key);
  });
  final take = maxPerDimension <= 0 ? 0 : maxPerDimension;
  return <String, double>{
    for (final entry in entries.take(take)) entry.key: entry.value,
  };
}

/// 一次每日推荐的状态。
class DailyRecommendState {
  const DailyRecommendState({
    required this.tracks,
    required this.date,
    this.stale = false,
    this.coldStart = false,
  });

  final List<Track> tracks;

  /// yyyy-MM-dd：该列表对应的推荐日期。
  final String date;

  /// true = 今日生成失败，展示旧日期缓存。
  final bool stale;

  /// true = 生成时 profile.isEmpty。
  final bool coldStart;
}

/// 每日推荐请求函数（由 service 注入，便于单测替换）。
typedef DailyRecommendFetcher = Future<DailyRecommendResult> Function({
  required String date,
  required Map<String, dynamic> profile,
  required List<String> excludeIds,
  required int limit,
});

/// 每日推荐服务：按天缓存、近 7 天排重、失败 stale 降级、并发合并。
class DailyRecommendService {
  DailyRecommendService({
    required SharedPreferences prefs,
    required String baseUrl,
    required String user,
    required DailyRecommendFetcher fetch,
    required TasteProfile Function() profileProvider,
    DateTime Function()? now,
    int limit = kDailyRecommendLimit,
  })  : _prefs = prefs,
        _baseUrl = baseUrl,
        _user = user,
        _fetch = fetch,
        _profileProvider = profileProvider,
        _now = now ?? dailyBeijingNow,
        _limit = limit;

  final SharedPreferences _prefs;
  final String _baseUrl;
  final String _user;
  final DailyRecommendFetcher _fetch;
  final TasteProfile Function() _profileProvider;
  final DateTime Function() _now;
  final int _limit;

  Future<DailyRecommendState>? _inFlight;

  /// dailyRecommendCacheKey(baseUrl, user)
  String get cacheKey => dailyRecommendCacheKey(_baseUrl, _user);

  /// 同步命中「今日缓存」：缓存可解析、date == today 且 tracks 非空
  /// → 返回 DailyRecommendState(tracks, date, stale: false, coldStart: profileProvider().isEmpty)；
  /// 否则返回 null。不发请求、不写缓存。
  DailyRecommendState? peekToday() {
    final cache = _readCache(_prefs.getString(cacheKey));
    if (cache == null) return null;
    final today = dailyDateKey(_now());
    if (cache.date != today || cache.tracks.isEmpty) return null;
    return DailyRecommendState(
      tracks: cache.tracks,
      date: cache.date,
      stale: false,
      coldStart: _profileProvider().isEmpty,
    );
  }

  /// 并发调用共享同一个在途 Future；完成后清理，失败后可重新发起。
  Future<DailyRecommendState> load() {
    final running = _inFlight;
    if (running != null) return running;
    final future = _load();
    _inFlight = future;
    unawaited(future.then<void>(
      (_) {
        if (identical(_inFlight, future)) _inFlight = null;
      },
      onError: (Object _) {
        if (identical(_inFlight, future)) _inFlight = null;
      },
    ));
    return future;
  }

  Future<DailyRecommendState> _load() async {
    final cache = _readCache(_prefs.getString(cacheKey));
    final now = _now();
    final today = dailyDateKey(now);
    final profile = _profileProvider();
    final coldStart = profile.isEmpty;

    if (cache != null && cache.date == today && cache.tracks.isNotEmpty) {
      return DailyRecommendState(
        tracks: cache.tracks,
        date: cache.date,
        stale: false,
        coldStart: coldStart,
      );
    }

    final excludeIds = _buildExcludeIds(cache, today);
    DailyRecommendResult result;
    try {
      result = await _fetch(
        date: today,
        profile: profile.toJson(),
        excludeIds: excludeIds,
        limit: _limit,
      );
    } catch (_) {
      if (cache != null && cache.tracks.isNotEmpty) {
        return DailyRecommendState(
          tracks: cache.tracks,
          date: cache.date,
          stale: true,
          coldStart: coldStart,
        );
      }
      rethrow;
    }

    try {
      final recent = <String, List<String>>{
        ...?cache?.recentDates,
      };
      recent.remove(today);
      recent[today] = result.tracks.map((t) => t.id).toList();
      final dates = recent.keys.toList()..sort();
      final skip = dates.length > kDailyRecommendRecentDays
          ? dates.length - kDailyRecommendRecentDays
          : 0;
      final kept = <String, List<String>>{
        for (final date in dates.skip(skip)) date: recent[date]!,
      };
      await _prefs.setString(
        cacheKey,
        jsonEncode(<String, dynamic>{
          'date': today,
          'generated_at': now.millisecondsSinceEpoch,
          'tracks': result.tracks.map((t) => t.toJson()).toList(),
          'recent_dates': kept,
        }),
      );
    } catch (_) {
      // 写缓存失败吞掉不阻断返回
    }

    return DailyRecommendState(
      tracks: result.tracks,
      date: today,
      stale: false,
      coldStart: coldStart,
    );
  }

  List<String> _buildExcludeIds(_DailyCache? cache, String today) {
    if (cache == null) return const <String>[];
    final dates = cache.recentDates.keys.where((d) => d != today).toList()
      ..sort();
    final skip = dates.length > kDailyRecommendRecentDays
        ? dates.length - kDailyRecommendRecentDays
        : 0;
    final seen = <String>{};
    final ids = <String>[];
    for (final date in dates.skip(skip)) {
      for (final id in cache.recentDates[date]!) {
        if (seen.add(id)) ids.add(id);
      }
    }
    return ids;
  }
}

class _DailyCache {
  const _DailyCache({
    required this.date,
    required this.tracks,
    required this.recentDates,
  });

  final String date;
  final List<Track> tracks;
  final Map<String, List<String>> recentDates;
}

_DailyCache? _readCache(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  dynamic decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final map = decoded.cast<String, dynamic>();
  final dateRaw = map['date'];
  if (dateRaw is! String || dateRaw.length != 10) return null;
  final tracksRaw = map['tracks'];
  if (tracksRaw is! List) return null;
  final tracks = <Track>[];
  for (final item in tracksRaw) {
    if (item is! Map) continue;
    try {
      tracks.add(Track.fromJson(item.cast<String, dynamic>()));
    } catch (_) {
      // 跳过损坏条目
    }
  }
  if (tracks.isEmpty) return null;
  final recentDates = <String, List<String>>{};
  final recentRaw = map['recent_dates'];
  if (recentRaw is Map) {
    recentRaw.forEach((key, value) {
      if (key is! String || value is! List) return;
      final ids = <String>[];
      for (final id in value) {
        if (id is String) ids.add(id);
      }
      recentDates[key] = ids;
    });
  }
  return _DailyCache(date: dateRaw, tracks: tracks, recentDates: recentDates);
}

/// 装配工厂：用当前会话构造 service。
DailyRecommendService createDailyRecommendService(
  AppController controller, {
  required SharedPreferences prefs,
  DateTime Function()? now,
}) {
  final baseUrl = controller.api?.baseUrl ?? controller.serverUrl ?? '';
  final user = controller.username ?? '';
  return DailyRecommendService(
    prefs: prefs,
    baseUrl: baseUrl,
    user: user,
    fetch: ({
      required String date,
      required Map<String, dynamic> profile,
      required List<String> excludeIds,
      required int limit,
    }) {
      final api = controller.api;
      if (api == null) {
        throw StateError('尚未登录');
      }
      return api.dailyRecommend(
        date: date,
        profile: profile,
        excludeIds: excludeIds,
        limit: limit,
      );
    },
    profileProvider: () => buildTasteProfile(
      controller.playbackHistory?.entries ?? const <PlaybackHistoryEntry>[],
      controller.favorites.values,
    ),
    now: now,
  );
}
