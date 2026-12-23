import 'dart:async';

import '../cache/audio_cache_base.dart';
import '../models/models.dart';
import '../stream/stream_policy.dart';
import 'daily_recommend.dart';
import 'tunnel_client.dart';

/// 下一首预缓存开关的偏好键（默认开启）；值沿用旧键名以兼容既有设置。
const String kNextPrefetchEnabledPref = 'daily_prefetch_enabled';
const String kDailyPrefetchEnabledPref = kNextPrefetchEnabledPref;

/// 当日推荐队列来源前缀：`daily:yyyy-MM-dd`。
const String dailyQueueSourcePrefix = 'daily:';

/// 触发预取前的防抖窗口：避免频繁切歌/重建队列时重复调度。
const Duration kNextPrefetchDebounce = Duration(seconds: 3);
const Duration kDailyPrefetchDebounce = kNextPrefetchDebounce;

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

/// 下一首预缓存协调器：
/// - 任意播放队列且正在播放时，经防抖后只传入下一首（最多一首）调度预取；
/// - 暂停、播放失败、没有下一首或开关关闭时清理预取窗口，避免占用隧道带宽与缓存保护位。
class NextTrackPrefetchCoordinator {
  NextTrackPrefetchCoordinator({
    required AudioCache? cache,
    bool Function()? isEnabled,
    Duration debounce = kNextPrefetchDebounce,
  })  : _cache = cache,
        _isEnabled = isEnabled ?? (() => true),
        _debounce = debounce;

  final AudioCache? _cache;
  final bool Function() _isEnabled;
  final Duration _debounce;
  Timer? _timer;
  bool _disposed = false;
  int _scheduleSeq = 0;

  /// 计划一次下一首预取：连续调用会重置防抖计时。
  void schedule({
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
    final seq = ++_scheduleSeq;
    _timer = Timer(_debounce, () {
      _timer = null;
      if (_disposed || seq != _scheduleSeq) return;
      if (!_isEnabled() || !isPlaying()) {
        cache.clearPrefetch();
        return;
      }
      final upcoming = upcomingProvider();
      if (upcoming.isEmpty) {
        cache.clearPrefetch();
        return;
      }
      unawaited(
        cache.prefetchUpcoming(
          upcoming.take(1).toList(),
          tunnelProvider,
          policy: policy,
        ),
      );
    });
  }

  /// 取消待触发的预取调度；[clear] 为 true 时同时清理排队/进行中的预取。
  void cancel({bool clear = true}) {
    _timer?.cancel();
    _timer = null;
    _scheduleSeq++;
    if (clear) _cache?.clearPrefetch();
  }

  void dispose() {
    _disposed = true;
    cancel(clear: true);
  }
}

/// 旧名称兼容别名。
typedef DailyPrefetchCoordinator = NextTrackPrefetchCoordinator;
