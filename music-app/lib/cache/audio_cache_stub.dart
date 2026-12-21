import '../models/models.dart';
import '../services/tunnel_client.dart';
import '../stream/stream_policy.dart';
import 'audio_cache_base.dart';

/// 无本地磁盘平台（Web）的空实现。
AudioCache createAudioCache() => StubAudioCache();

class StubAudioCache extends AudioCache {
  @override
  bool get isSupported => false;

  @override
  CacheStats get stats => const CacheStats(
        usedBytes: 0,
        limitBytes: defaultCacheLimitBytes,
        entryCount: 0,
        supported: false,
      );

  @override
  void recordPlayback(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider, {
    StreamPolicy? policy,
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
