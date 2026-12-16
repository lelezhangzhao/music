import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'lrc.dart';
import 'lyrics_cache.dart';

/// 歌词加载状态。
enum LyricsStatus { idle, loading, found, instrumental, notFound, error }

/// 歌词查询结果。
class LyricsFetchResult {
  const LyricsFetchResult({required this.status, this.document});

  final LyricsStatus status;
  final LyricsDocument? document;
}

class LyricsException implements Exception {
  const LyricsException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 从 LRCLIB 查询歌词（无需鉴权），并在 App 本地缓存 JSON，避免重复请求。
class LyricsRepository {
  LyricsRepository({
    http.Client? client,
    LyricsCacheStore? store,
    String? userAgent,
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _store = store ?? createLyricsCacheStore(),
        _userAgent = userAgent ?? defaultUserAgent;

  static const String defaultUserAgent =
      'LocalMusicApp/0.1.0 (https://github.com/lelezhangzhao/music)';

  static const Duration _networkTimeout = Duration(seconds: 8);
  static const int _notFoundTtlMs = 7 * 24 * 60 * 60 * 1000;
  static const int _foundTtlMs = 90 * 24 * 60 * 60 * 1000;

  final http.Client _client;
  final bool _ownsClient;
  final LyricsCacheStore _store;
  final String _userAgent;

  final Map<String, LyricsFetchResult> _memory = <String, LyricsFetchResult>{};

  /// 加载某首歌的歌词：优先内存 / 本地缓存，未命中或过期时查询 LRCLIB。
  ///
  /// [forceRefresh] 用于用户主动重试：跳过缓存直接查网络，网络失败仍回退旧缓存。
  Future<LyricsFetchResult> load(Track track, {bool forceRefresh = false}) async {
    final id = track.id;
    if (id.isEmpty) {
      return const LyricsFetchResult(status: LyricsStatus.notFound);
    }
    if (!forceRefresh) {
      final mem = _memory[id];
      if (mem != null) return mem;
    }

    LyricsFetchResult? stale;
    try {
      final cached = await _store.read(id);
      if (cached != null) {
        final result = _resultFromRecord(cached);
        if (result != null) {
          final fetchedAt = (cached['fetched_at'] as num?)?.toInt() ?? 0;
          final age = DateTime.now().millisecondsSinceEpoch - fetchedAt;
          final ttl =
              cached['status'] == 'not_found' ? _notFoundTtlMs : _foundTtlMs;
          final fresh = fetchedAt > 0 && age >= 0 && age < ttl;
          if (!forceRefresh && fresh) {
            _memory[id] = result;
            return result;
          }
          stale = result;
        }
      }
    } catch (_) {
      // 本地缓存损坏时忽略，继续走网络
    }

    try {
      final record = await _fetch(track);
      final stored = <String, dynamic>{
        ...record,
        'version': 1,
        'fetched_at': DateTime.now().millisecondsSinceEpoch,
      };
      unawaited(_store.write(id, stored));
      final result = _resultFromRecord(stored) ??
          const LyricsFetchResult(status: LyricsStatus.notFound);
      _memory[id] = result;
      return result;
    } catch (_) {
      if (stale != null) {
        _memory[id] = stale;
        return stale;
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _fetch(Track track) async {
    final queries = _buildQueries(track);
    if (queries.isEmpty) {
      return const <String, dynamic>{'status': 'not_found'};
    }
    final durationSec = track.duration;
    for (final query in queries) {
      final exact = await _getExact(query.title, query.artist, durationSec);
      if (exact != null) {
        final record = _recordFromItem(exact);
        if (record != null) return record;
      }
    }
    for (final query in queries) {
      final items = await _search(query.title, query.artist);
      if (items.isEmpty) continue;
      final best = pickBestLrclibCandidate(items, durationSec);
      if (best != null) {
        final record = _recordFromItem(best);
        if (record != null) return record;
      }
    }
    return const <String, dynamic>{'status': 'not_found'};
  }

  Future<Map<String, dynamic>?> _getExact(
    String title,
    String artist,
    double durationSec,
  ) async {
    if (durationSec <= 0) return null;
    final data = await _getJson(Uri.https('lrclib.net', '/api/get', {
      'track_name': title,
      'artist_name': artist,
      'duration': '${durationSec.round()}',
    }));
    if (data is Map) return data.cast<String, dynamic>();
    return null;
  }

  Future<List<Map<String, dynamic>>> _search(String title, String artist) async {
    final data = await _getJson(Uri.https('lrclib.net', '/api/search', {
      'track_name': title,
      'artist_name': artist,
    }));
    if (data is! List) return const <Map<String, dynamic>>[];
    return data
        .whereType<Map>()
        .map((e) => e.cast<String, dynamic>())
        .toList();
  }

  Future<Object?> _getJson(Uri uri) async {
    final response = await _client.get(uri, headers: {
      'User-Agent': _userAgent,
      'Accept': 'application/json',
    }).timeout(_networkTimeout);
    if (response.statusCode == 200) {
      return jsonDecode(utf8.decode(response.bodyBytes));
    }
    if (response.statusCode == 404 || response.statusCode == 400) {
      return null;
    }
    if (response.statusCode == 429) {
      throw const LyricsException('歌词服务请求过于频繁，请稍后再试');
    }
    throw LyricsException('歌词服务异常（${response.statusCode}）');
  }

  Map<String, dynamic>? _recordFromItem(Map<String, dynamic> item) {
    final synced = (item['syncedLyrics'] as String?)?.trim() ?? '';
    final plain = (item['plainLyrics'] as String?)?.trim() ?? '';
    final instrumental = item['instrumental'] == true;
    final matchedTitle =
        (item['trackName'] ?? item['name'] ?? '').toString();
    final matchedArtist = (item['artistName'] ?? '').toString();
    if (synced.isNotEmpty) {
      return <String, dynamic>{
        'status': 'ok',
        'synced': synced,
        'plain': plain,
        'matched_title': matchedTitle,
        'matched_artist': matchedArtist,
      };
    }
    if (plain.isNotEmpty) {
      return <String, dynamic>{
        'status': 'ok',
        'plain': plain,
        'matched_title': matchedTitle,
        'matched_artist': matchedArtist,
      };
    }
    if (instrumental) {
      return <String, dynamic>{
        'status': 'instrumental',
        'matched_title': matchedTitle,
        'matched_artist': matchedArtist,
      };
    }
    return null;
  }

  LyricsFetchResult? _resultFromRecord(Map<String, dynamic> record) {
    final status = record['status']?.toString() ?? '';
    switch (status) {
      case 'instrumental':
        return const LyricsFetchResult(status: LyricsStatus.instrumental);
      case 'not_found':
        return const LyricsFetchResult(status: LyricsStatus.notFound);
      case 'ok':
        final syncedRaw = (record['synced'] as String?)?.trim() ?? '';
        if (syncedRaw.isNotEmpty) {
          final doc = parseSyncedLrc(syncedRaw);
          if (!doc.isEmpty) {
            return LyricsFetchResult(status: LyricsStatus.found, document: doc);
          }
        }
        final plainRaw = (record['plain'] as String?)?.trim() ?? '';
        if (plainRaw.isNotEmpty) {
          final doc = parsePlainLyrics(plainRaw);
          if (!doc.isEmpty) {
            return LyricsFetchResult(status: LyricsStatus.found, document: doc);
          }
        }
        return const LyricsFetchResult(status: LyricsStatus.notFound);
      default:
        return null;
    }
  }

  void dispose() {
    if (_ownsClient) _client.close();
  }
}

class _LyricsQuery {
  const _LyricsQuery(this.title, this.artist);

  final String title;
  final String artist;

  @override
  bool operator ==(Object other) =>
      other is _LyricsQuery && other.title == title && other.artist == artist;

  @override
  int get hashCode => Object.hash(title, artist);
}

List<_LyricsQuery> _buildQueries(Track track) {
  final rawTitle = track.title.trim();
  final rawArtist = track.artist.trim();
  final cleanedTitle = _cleanTitle(rawTitle);
  final primaryArtist = _primaryArtist(track);
  final queries = <_LyricsQuery>[];
  void add(String title, String artist) {
    if (title.isEmpty || artist.isEmpty) return;
    final query = _LyricsQuery(title, artist);
    if (!queries.contains(query)) queries.add(query);
  }

  add(rawTitle, rawArtist);
  add(cleanedTitle, rawArtist);
  add(rawTitle, primaryArtist);
  add(cleanedTitle, primaryArtist);
  return queries.take(3).toList();
}

/// 去掉歌名里的括号补充说明，如 `(Live)`、`（伴奏）`、`[DJ版]`。
String _cleanTitle(String title) {
  var text = title.replaceAll(RegExp(r'[\(（\[【][^\)）\]】]*[\)）\]】]'), ' ');
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return text.isEmpty ? title.trim() : text;
}

/// 取主要歌手名，用于去掉多人合唱后缀后的兜底查询。
String _primaryArtist(Track track) {
  if (track.artists.isNotEmpty) {
    final first = track.artists.first.trim();
    if (first.isNotEmpty) return first;
  }
  final raw = track.artist.trim();
  if (raw.isEmpty) return '';
  final parts = raw
      .split(RegExp(
        r'\s*(?:/|、|&|,|，|;|；|\bfeat\.?|\bft\.?|\bwith\b)\s*',
        caseSensitive: false,
      ))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  return parts.isEmpty ? raw : parts.first;
}

/// 从 LRCLIB 搜索结果中挑选最合适的一条：
/// 优先带同步歌词的版本，其次纯文本歌词，再次纯音乐标记；同等条件下取时长最接近的。
Map<String, dynamic>? pickBestLrclibCandidate(
  List<Map<String, dynamic>> items,
  double trackDurationSec,
) {
  if (items.isEmpty) return null;
  bool hasSynced(Map<String, dynamic> item) =>
      ((item['syncedLyrics'] as String?) ?? '').trim().isNotEmpty;
  bool hasPlain(Map<String, dynamic> item) =>
      ((item['plainLyrics'] as String?) ?? '').trim().isNotEmpty;
  bool isInstrumental(Map<String, dynamic> item) => item['instrumental'] == true;

  List<Map<String, dynamic>> pool =
      items.where((i) => hasSynced(i) && !isInstrumental(i)).toList();
  if (pool.isEmpty) pool = items.where(hasSynced).toList();
  if (pool.isEmpty) {
    pool = items.where((i) => hasPlain(i) && !isInstrumental(i)).toList();
  }
  if (pool.isEmpty) pool = items.where(hasPlain).toList();
  if (pool.isEmpty) pool = items.where(isInstrumental).toList();
  if (pool.isEmpty) return null;
  if (pool.length == 1 || trackDurationSec <= 0) return pool.first;

  var best = pool.first;
  var bestDiff = double.infinity;
  for (final item in pool) {
    final duration = (item['duration'] as num?)?.toDouble();
    if (duration == null || duration <= 0) continue;
    final diff = (duration - trackDurationSec).abs();
    if (diff < bestDiff) {
      bestDiff = diff;
      best = item;
    }
  }
  return best;
}
