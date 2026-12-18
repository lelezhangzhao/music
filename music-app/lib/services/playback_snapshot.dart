import '../models/models.dart';
import 'play_queue.dart';

/// 播放快照最多持久化的曲目数；超出时保留当前曲目附近的窗口。
const int maxPersistedQueueTracks = 600;

/// 生成可写入本地存储的播放快照。
///
/// 队列超过 [maxTracks] 时截取以当前曲目为中心的窗口：
/// - 非随机模式：保存窗口切片并按顺序重建 `order`/`cursor`；
/// - 随机模式：按原洗牌顺序过滤出窗口内曲目并映射为窗口内下标，
///   保证恢复后的播放顺序与当前曲目仍然一致。
Map<String, dynamic> buildPlaybackSnapshot({
  required List<Track> tracks,
  required int currentIndex,
  required PlaybackMode mode,
  required List<int> order,
  required int cursor,
  required Duration position,
  int maxTracks = maxPersistedQueueTracks,
  String? queueSource,
}) {
  final safePositionMs =
      position.inMilliseconds < 0 ? 0 : position.inMilliseconds;
  if (tracks.isEmpty) {
    return <String, dynamic>{
      'tracks': const <Track>[],
      'currentIndex': 0,
      'mode': mode.name,
      'order': const <int>[],
      'cursor': -1,
      'position_ms': safePositionMs,
      'source_tracked': true,
      if (queueSource != null && queueSource.isNotEmpty)
        'queue_source': queueSource,
    };
  }

  final safeCurrent = currentIndex.clamp(0, tracks.length - 1).toInt();
  final limit = maxTracks < 1 ? 1 : maxTracks;
  final List<Track> windowTracks;
  final int windowCurrent;
  final List<int> windowOrder;
  final int windowCursor;

  if (tracks.length <= limit) {
    windowTracks = tracks;
    windowCurrent = safeCurrent;
    if (mode == PlaybackMode.shuffle &&
        isValidPlaybackOrder(order, tracks.length) &&
        order.contains(safeCurrent)) {
      windowOrder = List<int>.from(order);
      windowCursor = order.indexOf(safeCurrent);
    } else {
      windowOrder = _identityOrder(tracks.length);
      windowCursor = safeCurrent;
    }
  } else {
    final start =
        (safeCurrent - limit ~/ 2).clamp(0, tracks.length - limit).toInt();
    final end = start + limit;
    windowTracks = tracks.sublist(start, end);
    windowCurrent = safeCurrent - start;
    if (mode == PlaybackMode.shuffle &&
        isValidPlaybackOrder(order, tracks.length)) {
      final localOrder = <int>[];
      for (final index in order) {
        if (index >= start && index < end) {
          localOrder.add(index - start);
        }
      }
      if (localOrder.length == windowTracks.length &&
          localOrder.contains(windowCurrent)) {
        windowOrder = localOrder;
        windowCursor = localOrder.indexOf(windowCurrent);
      } else {
        windowOrder = _identityOrder(windowTracks.length);
        windowCursor = windowCurrent;
      }
    } else {
      windowOrder = _identityOrder(windowTracks.length);
      windowCursor = windowCurrent;
    }
  }

  return <String, dynamic>{
    'tracks': windowTracks.map((t) => t.toJson()).toList(),
    'currentIndex': windowCurrent,
    'mode': mode.name,
    'order': windowOrder,
    'cursor': windowCursor < 0 ? 0 : windowCursor,
    'position_ms': safePositionMs,
    'source_tracked': true,
    if (queueSource != null && queueSource.isNotEmpty)
      'queue_source': queueSource,
  };
}

/// 判断 [order] 是否为 `0..length-1` 的合法排列。
bool isValidPlaybackOrder(List<int> order, int length) {
  if (order.length != length) return false;
  final seen = List<bool>.filled(length, false);
  for (final value in order) {
    if (value < 0 || value >= length || seen[value]) return false;
    seen[value] = true;
  }
  return true;
}

List<int> _identityOrder(int length) => List<int>.generate(length, (i) => i);
