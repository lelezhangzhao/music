import 'dart:async';

import '../cache/audio_cache_base.dart';
import '../models/models.dart';
import '../stream/stream_policy.dart';
import 'daily_recommend.dart';
import 'tunnel_client.dart';

/// 每日推荐下一首预取开关的偏好键（默认开启）。
const String kDailyPrefetchEnabledPref = 'daily_prefetch_enabled';

/// 当日推荐队列来源前缀：`daily:yyyy-MM-dd`。
const String dailyQueueSourcePrefix = 'daily:';

/// 触发预取前的防抖窗口：避免频繁切歌/重建队列时重复调度。
const Duration kDailyPrefetchDebounce = Duration(seconds: 3);

final RegExp _dailyDatePattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

String dailyQueueSource(String date) => '$dailyQueueSourcePrefix$date';

/// 从队列来源解析推荐日期；非每日推荐队列返回 null。
String? dailyQueueDateOf(String? source) {
  if (source == null || !source.startsWith(dailyQueueSourcePrefix)) return null;
  final date = source.substring(dailyQueueSourcePrefix.length).trim();
  if (!_dailyDatePattern.hasMatch(date)) return null;
  return date;
}

/// 队列来源是否为「今天」的每日推荐（往日的缓存推荐不再触发预取）。
bool isTodayDailyQueue(String? source, {DateTime? now}) {
  final date = dailyQueueDateOf(source);
  if (date == null) return false;
  return date == dailyDateKey(now ?? DateTime.now());
}

/// 当日推荐列表的下一首预取协调器：
/// - 仅在队列来源为当日每日推荐且正在播放时，经防抖后为下一首调度预取；
/// - 非当日、暂停、播放失败时立即清理预取窗口，避免占用隧道带宽与缓存保护位。
class DailyPrefetchCoordinator {
  DailyPrefetchCoordinator({
    required AudioCache? cache,
    bool Function()? isEnabled,
    DateTime Function()? now,
    Duration debounce = kDailyPrefetchDebounce,
  })  : _cache = cache,
        _isEnabled = isEnabled ?? (() => true),
        _now = now ?? DateTime.now,
        _debounce = debounce;

  final AudioCache? _cache;
  final bool Function() _isEnabled;
  final DateTime Function() _now;
  final Duration _debounce;
  Timer? _timer;
  bool _disposed = false;
  String? _pendingSource;

  /// 计划一次预取：同一队列来源的连续调用会重置防抖计时；
  /// 非当日每日推荐队列立即清理预取并返回。
  void schedule({
    required String? queueSource,
    required List<Track> Function() upcomingProvider,
    required bool Function() isPlaying,
    required Future<TunnelClient?> Function() tunnelProvider,
    StreamPolicy? policy,
  }) {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    final cache = _cache;
    if (cache == null) return;
    if (!isTodayDailyQueue(queueSource, now: _now())) {
      _pendingSource = null;
      cache.clearPrefetch();
      return;
    }
    _pendingSource = queueSource;
    _timer = Timer(_debounce, () {
      _timer = null;
      if (_disposed || _pendingSource != queueSource) return;
      if (!_isEnabled()) {
        cache.clearPrefetch();
        return;
      }
      if (!isTodayDailyQueue(queueSource, now: _now()) || !isPlaying()) {
        cache.clearPrefetch();
        return;
      }
      final upcoming = upcomingProvider();
      if (upcoming.isEmpty) {
        cache.clearPrefetch();
        return;
      }
      unawaited(
        cache.prefetchUpcoming(upcoming, tunnelProvider, policy: policy),
      );
    });
  }

  /// 取消待触发的预取调度；[clear] 为 true 时同时清理排队/进行中的预取。
  void cancel({bool clear = true}) {
    _timer?.cancel();
    _timer = null;
    _pendingSource = null;
    if (clear) _cache?.clearPrefetch();
  }

  void dispose() {
    _disposed = true;
    cancel(clear: true);
  }
}
