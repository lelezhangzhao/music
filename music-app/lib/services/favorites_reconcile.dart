import 'dart:convert';

import '../models/models.dart';

/// 本地收藏与当前曲库对账后的结果。
class FavoritesSyncResult {
  const FavoritesSyncResult({
    required this.favorites,
    required this.remapped,
    required this.removed,
    required this.refreshed,
  });

  /// 对账后的收藏，键为最新曲目 ID，保持原有收藏顺序。
  final Map<String, Track> favorites;

  /// 旧 ID 失效后匹配到新曲目 ID 的收藏数量。
  final int remapped;

  /// 曲库中已不存在且无法匹配的收藏数量。
  final int removed;

  /// ID 未变但曲目快照有更新的数量。
  final int refreshed;

  bool get changed => remapped > 0 || removed > 0 || refreshed > 0;
}

/// 匹配迁移曲目时的最低分数，低于该分数视为不可靠、宁可移除也不误配。
const int favoriteMatchMinScore = 70;

/// 用当前曲库对账本地收藏。
///
/// 曲库文件重命名或重建元数据后，music-agent 按相对路径计算的曲目 ID 会变化，
/// 而本地收藏持久化的是旧 ID：直接拿旧 ID 去服务端过滤会导致「收藏数量」与
/// 「收藏列表」不一致。对账流程：
/// 1. 按 [fetchByIds] 批量查询仍存在的收藏并刷新曲目快照；
/// 2. 对失配的旧收藏，用 [search] 搜索候选曲目，再按文件特征/元数据匹配新 ID；
/// 3. 匹配不到（曲目已被删除）的旧收藏会被移除。
///
/// 任一网络请求失败都会抛出异常且不返回半成品，由调用方保留原始收藏。
Future<FavoritesSyncResult> reconcileFavorites({
  required Map<String, Track> favorites,
  required Future<TrackPage> Function(List<String> ids, int limit, int offset)
      fetchByIds,
  required Future<TrackPage> Function(String query) search,
  bool Function()? isCanceled,
}) async {
  FavoritesSyncResult unchanged() => FavoritesSyncResult(
        favorites: Map<String, Track>.of(favorites),
        remapped: 0,
        removed: 0,
        refreshed: 0,
      );

  if (favorites.isEmpty) return unchanged();

  final ids = favorites.keys.toList(growable: false);
  final resolvedById = <String, Track>{};
  const idBatchSize = 50;
  for (var start = 0; start < ids.length; start += idBatchSize) {
    final end =
        start + idBatchSize > ids.length ? ids.length : start + idBatchSize;
    final batch = ids.sublist(start, end);
    var offset = 0;
    while (true) {
      final page = await fetchByIds(batch, 200, offset);
      for (final track in page.tracks) {
        if (track.id.isNotEmpty) resolvedById[track.id] = track;
      }
      offset += page.tracks.length;
      if (page.tracks.isEmpty || offset >= page.total) break;
    }
    if (isCanceled?.call() ?? false) return unchanged();
  }

  final out = <String, Track>{};
  var remapped = 0;
  var removed = 0;
  var refreshed = 0;
  for (final entry in favorites.entries) {
    if (isCanceled?.call() ?? false) return unchanged();
    final stale = entry.value;
    final matched = resolvedById[entry.key] ?? resolvedById[stale.id];
    if (matched != null) {
      out[matched.id] = matched;
      if (!_sameTrack(stale, matched)) refreshed++;
      continue;
    }
    final replacement = await _findReplacement(
      stale,
      search,
      takenIds: out.keys.toSet(),
      isCanceled: isCanceled,
    );
    if (isCanceled?.call() ?? false) return unchanged();
    if (replacement != null) {
      out[replacement.id] = replacement;
      remapped++;
    } else {
      removed++;
    }
  }
  return FavoritesSyncResult(
    favorites: out,
    remapped: remapped,
    removed: removed,
    refreshed: refreshed,
  );
}

Future<Track?> _findReplacement(
  Track stale,
  Future<TrackPage> Function(String query) search, {
  required Set<String> takenIds,
  bool Function()? isCanceled,
}) async {
  final candidates = <String, Track>{};
  for (final term in favoriteSearchTerms(stale)) {
    if (isCanceled?.call() ?? false) return null;
    final page = await search(term);
    for (final track in page.tracks) {
      if (track.id.isNotEmpty) candidates[track.id] = track;
    }
    final match = matchMovedFavorite(
      stale,
      candidates.values,
      takenIds: takenIds,
    );
    if (match != null) return match;
  }
  return null;
}

/// 为失配的旧收藏构造服务端搜索词：原歌名、按分隔符拆出的片段、歌手。
List<String> favoriteSearchTerms(Track track) {
  final terms = <String>[];
  void add(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return;
    final lower = trimmed.toLowerCase();
    if (terms.any((e) => e.toLowerCase() == lower)) return;
    terms.add(trimmed);
  }

  final title = track.title.trim();
  if (title.isNotEmpty) {
    add(title);
    for (final sep in const [' - ', ' – ', ' — ', ' - ']) {
      if (!title.contains(sep)) continue;
      final parts = title
          .split(sep)
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      if (parts.length > 1) {
        // 旧歌名可能把「歌手 - 歌名」整体作为 title，拆开后优先搜索较长片段。
        parts.sort((a, b) => b.length.compareTo(a.length));
        for (final part in parts.take(2)) {
          add(part);
        }
      }
      break;
    }
  }
  add(track.artist);
  return terms.take(4).toList(growable: false);
}

/// 在候选曲目中为失配收藏寻找唯一的新曲目。
Track? matchMovedFavorite(
  Track stale,
  Iterable<Track> candidates, {
  Set<String> takenIds = const <String>{},
}) {
  Track? best;
  var bestScore = 0;
  var tie = false;
  for (final candidate in candidates) {
    if (candidate.id.isEmpty ||
        candidate.id == stale.id ||
        takenIds.contains(candidate.id)) {
      continue;
    }
    final score = favoriteMatchScore(stale, candidate);
    if (score < favoriteMatchMinScore) continue;
    if (score > bestScore) {
      best = candidate;
      bestScore = score;
      tie = false;
    } else if (score == bestScore) {
      tie = true;
    }
  }
  if (best == null || tie) return null;
  return best;
}

/// 计算旧收藏与候选曲目的匹配分数（0 表示不匹配）。
int favoriteMatchScore(Track stale, Track candidate) {
  final staleExt = stale.ext.trim().toLowerCase();
  final candExt = candidate.ext.trim().toLowerCase();
  final extCompatible =
      staleExt.isEmpty || candExt.isEmpty || staleExt == candExt;
  final sameSize = stale.size > 0 && stale.size == candidate.size;
  final sameMtime = stale.mtime > 0 && stale.mtime == candidate.mtime;
  final staleTitle = _normText(stale.title);
  final candTitle = _normText(candidate.title);
  final staleArtist = _normText(stale.artist);
  final candArtist = _normText(candidate.artist);
  final sameTitle = staleTitle.isNotEmpty && staleTitle == candTitle;
  final sameArtist = staleArtist == candArtist;
  final sameTitleArtist = sameTitle && sameArtist;
  final swapped = staleTitle.isNotEmpty &&
      staleArtist.isNotEmpty &&
      staleTitle == candArtist &&
      staleArtist == candTitle;
  final sameRid =
      stale.rid.trim().isNotEmpty && stale.rid.trim() == candidate.rid.trim();

  // 纯改名：文件大小、mtime、扩展名均未变，是最可靠的特征。
  if (sameSize && sameMtime && extCompatible) return 100;
  if (sameRid && sameSize && extCompatible) return 92;
  if (sameTitleArtist && extCompatible && sameSize) return 88;
  if (sameTitleArtist && extCompatible) return 84;
  if (swapped && extCompatible) return 78;
  if (sameTitle && sameSize && extCompatible) return 74;
  if (sameTitle && sameMtime && extCompatible) return 72;
  return 0;
}

String _normText(String value) => value
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r'[\s\u3000]+'), ' ');

bool _sameTrack(Track a, Track b) =>
    jsonEncode(a.toJson()) == jsonEncode(b.toJson());
