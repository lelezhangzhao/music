import 'dart:convert';

import '../models/models.dart';
import 'poweramp_playlist.dart';

/// 计算筛选条件对应的播放队列来源标识。
///
/// 参数 key 与列表值排序后序列化，保证同一组筛选条件在不同时刻乃至应用重启后
/// 得到一致的标识，用于判断播放队列是否仍属于当前筛选结果。
String filterQueueSource(Map<String, dynamic> query) {
  final normalized = <String, dynamic>{};
  final keys = query.keys.toList()..sort();
  for (final key in keys) {
    final value = query[key];
    if (value is Iterable) {
      normalized[key] = value.map((e) => e.toString()).toList()..sort();
    } else if (value != null) {
      normalized[key] = value.toString();
    }
  }
  return jsonEncode(normalized);
}

/// [ShuffleQueueLoader] 需要的最小播放器队列能力。
abstract class ShuffleQueueTarget {
  String? get queueSource;

  /// 当前队列来源是否已被记录（旧版本快照没有来源信息）。
  bool get queueSourceTracked;

  int get queueLength;

  Track? get current;

  bool expandQueue(
    List<Track> tracks, {
    String? keepTrackId,
    String? source,
    bool adopt = false,
  });
}

/// 把「只加载了首屏分页」的播放队列扩展为当前筛选结果的全量曲目，
/// 让随机播放真正覆盖全部歌曲，而不是反复命中首屏里的少量曲目。
class ShuffleQueueLoader {
  ShuffleQueueLoader({
    this.pageSize = powerampPlaylistPageSize,
    this.concurrency = powerampPlaylistFetchConcurrency,
    this.maxAttempts = 3,
  });

  final int pageSize;
  final int concurrency;
  final int maxAttempts;

  final Set<String> _loadingSources = <String>{};

  /// 是否正在为 [source] 拉取全量曲目。
  bool isLoading(String source) => _loadingSources.contains(source);

  /// 为 [target] 拉取并应用完整队列。
  ///
  /// - 仅当 [target] 的队列来源仍为 [source] 时才扩展，用户在加载期间切到
  ///   其它播放列表时不会覆盖队列；
  /// - 队列已达到 [expectedTotal] 时直接返回 false；
  /// - 拉取过程中 [isCurrent] 变为 false（筛选条件/会话切换）则放弃；
  /// - 失败静默返回 false，保留现有队列不打断播放。
  Future<bool> expand({
    required ShuffleQueueTarget target,
    required String source,
    required int expectedTotal,
    required Future<TrackPage> Function(int limit, int offset) fetchPage,
    required bool Function() isCurrent,
    bool adopt = false,
  }) async {
    if (source.isEmpty || _loadingSources.contains(source)) return false;
    bool canApply() {
      if (target.queueSource == source) return true;
      // 旧版本快照未记录队列来源：允许把遗留队列归属到当前筛选条件。
      return adopt && target.queueSource == null && !target.queueSourceTracked;
    }

    if (!canApply()) return false;
    if (expectedTotal > 0 && target.queueLength >= expectedTotal) {
      return false;
    }
    _loadingSources.add(source);
    try {
      final tracks = await fetchAllTracksForPlaylist(
        fetchPage: fetchPage,
        pageSize: pageSize,
        concurrency: concurrency,
        maxAttempts: maxAttempts,
        isCanceled: () => !isCurrent(),
      );
      if (!isCurrent() || !canApply()) return false;
      return target.expandQueue(
        tracks,
        keepTrackId: target.current?.id,
        source: source,
        adopt: adopt,
      );
    } catch (_) {
      return false;
    } finally {
      _loadingSources.remove(source);
    }
  }
}
