import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/cache/audio_cache_base.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/daily_prefetch.dart';
import 'package:music_app/services/tunnel_client.dart';

void main() {
  final now = DateTime(2026, 12, 21, 10, 0);
  const trackA = Track(id: 'a', title: '甲', artist: '歌手', ext: 'flac');
  const trackB = Track(id: 'b', title: '乙', artist: '歌手', ext: 'flac');

  group('每日推荐队列来源解析', () {
    test('dailyQueueSource 与 dailyQueueDateOf', () {
      expect(dailyQueueSource('2026-12-21'), 'daily:2026-12-21');
      expect(dailyQueueDateOf('daily:2026-12-21'), '2026-12-21');
      expect(dailyQueueDateOf('daily: 2026-12-21 '), '2026-12-21');
      expect(dailyQueueDateOf(' daily:2026-12-21 '), isNull);
      expect(dailyQueueDateOf('daily:'), isNull);
      expect(dailyQueueDateOf('daily:2026-1-2'), isNull);
      expect(dailyQueueDateOf('home'), isNull);
      expect(dailyQueueDateOf(null), isNull);
    });

    test('isTodayDailyQueue 仅匹配当日日期', () {
      expect(isTodayDailyQueue('daily:2026-12-21', now: now), isTrue);
      expect(isTodayDailyQueue('daily:2026-12-20', now: now), isFalse);
      expect(isTodayDailyQueue('daily:2026-12-22', now: now), isFalse);
      expect(isTodayDailyQueue('favorites', now: now), isFalse);
      expect(isTodayDailyQueue(null, now: now), isFalse);
    });
  });

  group('DailyPrefetchCoordinator', () {
    late DateTime current;
    late _FakeAudioCache cache;

    setUp(() {
      current = now;
      cache = _FakeAudioCache();
    });

    DailyPrefetchCoordinator buildCoordinator({
      bool enabled = true,
      Duration debounce = const Duration(milliseconds: 20),
    }) =>
        DailyPrefetchCoordinator(
          cache: cache,
          isEnabled: () => enabled,
          now: () => current,
          debounce: debounce,
        );

    test('防抖后为下一首调度预取，连续调用只触发一次', () async {
      final coordinator = buildCoordinator();
      addTearDown(coordinator.dispose);
      Future<TunnelClient?> provider() async => null;

      for (var i = 0; i < 3; i++) {
        coordinator.schedule(
          queueSource: dailyQueueSource('2026-12-21'),
          upcomingProvider: () => const <Track>[trackB],
          isPlaying: () => true,
          tunnelProvider: provider,
        );
      }
      expect(cache.prefetchCalls, 0);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(cache.prefetchCalls, 1);
      expect(cache.lastTracks, <Track>[trackB]);
      expect(cache.lastTunnelProvider, same(provider));
      expect(cache.clearCalls, 0);
    });

    test('非当日或非每日推荐来源立即清理预取', () async {
      final coordinator = buildCoordinator();
      addTearDown(coordinator.dispose);

      coordinator.schedule(
        queueSource: 'favorites',
        upcomingProvider: () => const <Track>[trackB],
        isPlaying: () => true,
        tunnelProvider: () async => null,
      );
      expect(cache.clearCalls, 1);

      coordinator.schedule(
        queueSource: dailyQueueSource('2026-12-20'),
        upcomingProvider: () => const <Track>[trackB],
        isPlaying: () => true,
        tunnelProvider: () async => null,
      );
      expect(cache.clearCalls, 2);

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(cache.prefetchCalls, 0);
    });

    test('开关关闭、暂停或已跨天时不触发并清理预取', () async {
      var enabled = false;
      final disabled = DailyPrefetchCoordinator(
        cache: cache,
        isEnabled: () => enabled,
        now: () => current,
        debounce: const Duration(milliseconds: 10),
      );
      disabled.schedule(
        queueSource: dailyQueueSource('2026-12-21'),
        upcomingProvider: () => const <Track>[trackB],
        isPlaying: () => true,
        tunnelProvider: () async => null,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(cache.prefetchCalls, 0);
      expect(cache.clearCalls, 1);
      disabled.dispose();

      enabled = true;
      var playing = true;
      var upcoming = const <Track>[trackB];
      final coordinator = DailyPrefetchCoordinator(
        cache: cache,
        isEnabled: () => enabled,
        now: () => current,
        debounce: const Duration(milliseconds: 10),
      );
      addTearDown(coordinator.dispose);

      // 防抖窗口内暂停
      playing = false;
      coordinator.schedule(
        queueSource: dailyQueueSource('2026-12-21'),
        upcomingProvider: () => upcoming,
        isPlaying: () => playing,
        tunnelProvider: () async => null,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(cache.prefetchCalls, 0);
      expect(cache.clearCalls, 3);

      // 防抖窗口内跨天
      playing = true;
      coordinator.schedule(
        queueSource: dailyQueueSource('2026-12-21'),
        upcomingProvider: () => upcoming,
        isPlaying: () => playing,
        tunnelProvider: () async => null,
      );
      current = DateTime(2026, 12, 22, 0, 0, 1);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(cache.prefetchCalls, 0);
      expect(cache.clearCalls, 4);

      // 下一首为空
      current = DateTime(2026, 12, 21, 23, 59, 0);
      // 注意 now 为 23:59 仍属 12-21 当日
      upcoming = const <Track>[];
      coordinator.schedule(
        queueSource: dailyQueueSource('2026-12-21'),
        upcomingProvider: () => upcoming,
        isPlaying: () => playing,
        tunnelProvider: () async => null,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(cache.prefetchCalls, 0);
      expect(cache.clearCalls, 5);
    });

    test('cancel 与 dispose 阻止待触发的预取', () async {
      final coordinator = buildCoordinator(
        debounce: const Duration(milliseconds: 10),
      );
      coordinator.schedule(
        queueSource: dailyQueueSource('2026-12-21'),
        upcomingProvider: () => const <Track>[trackA, trackB],
        isPlaying: () => true,
        tunnelProvider: () async => null,
      );
      coordinator.cancel(clear: false);
      expect(cache.clearCalls, 0);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(cache.prefetchCalls, 0);

      coordinator.schedule(
        queueSource: dailyQueueSource('2026-12-21'),
        upcomingProvider: () => const <Track>[trackA],
        isPlaying: () => true,
        tunnelProvider: () async => null,
      );
      coordinator.cancel();
      expect(cache.clearCalls, 1);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(cache.prefetchCalls, 0);

      coordinator.schedule(
        queueSource: dailyQueueSource('2026-12-21'),
        upcomingProvider: () => const <Track>[trackA],
        isPlaying: () => true,
        tunnelProvider: () async => null,
      );
      coordinator.dispose();
      expect(cache.clearCalls, 2);
      coordinator.schedule(
        queueSource: dailyQueueSource('2026-12-21'),
        upcomingProvider: () => const <Track>[trackA],
        isPlaying: () => true,
        tunnelProvider: () async => null,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(cache.prefetchCalls, 0);
    });
  });
}

class _FakeAudioCache extends AudioCache {
  int prefetchCalls = 0;
  int clearCalls = 0;
  List<Track> lastTracks = const <Track>[];
  Future<TunnelClient?> Function()? lastTunnelProvider;

  @override
  bool get isSupported => true;

  @override
  CacheStats get stats => const CacheStats(
        usedBytes: 0,
        limitBytes: defaultCacheLimitBytes,
        entryCount: 0,
        supported: true,
      );

  @override
  Future<void> prefetchUpcoming(
    List<Track> tracks,
    Future<TunnelClient?> Function() tunnelProvider, {
    policy,
  }) async {
    prefetchCalls++;
    lastTracks = List<Track>.of(tracks);
    lastTunnelProvider = tunnelProvider;
  }

  @override
  void clearPrefetch() {
    clearCalls++;
  }

  @override
  void recordPlayback(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider, {
    policy,
  }) {}

  @override
  void setNowPlaying(String? trackId) {}

  @override
  Future<void> setLimitBytes(int bytes) async {}

  @override
  Future<int> enforceLimit() async => 0;

  @override
  Future<void> clear() async {}

  @override
  Future<bool> requestStorageAccess() async => false;

  @override
  Future<void> reloadLocation() async {}

  @override
  Future<void> scanMediaFiles(List<String> paths) async {}
}
