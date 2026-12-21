import 'package:flutter/foundation.dart';

import '../models/models.dart';
import '../services/tunnel_client.dart';
import '../stream/stream_policy.dart';

/// 默认本地缓存上限：50 GB。
const int defaultCacheLimitBytes = 50 * 1024 * 1024 * 1024;

/// 缓存变体标识：原文件与 128K 转码省流版。
const String cacheVariantOrig = 'orig';
const String cacheVariantLow128 = 'low128';

/// 低码率独立配额：总上限的 10%，下限 1GB、上限 5GB（且不超过总上限）。
const int lowVariantMinLimitBytes = 1 * 1024 * 1024 * 1024;
const int lowVariantMaxLimitBytes = 5 * 1024 * 1024 * 1024;
const int lowVariantLimitPercent = 10;

/// 同曲已缓存高码率原文件时，低码率变体超过 7 天未被命中则清理。
const int lowVariantTtlMs = 7 * 24 * 60 * 60 * 1000;

/// 计算低码率变体独立配额：min(5GB, max(1GB, 10% × 总上限))。
int lowVariantLimitBytesFor(int limitBytes) {
  if (limitBytes <= 0) return 0;
  var low = limitBytes * lowVariantLimitPercent ~/ 100;
  if (low < lowVariantMinLimitBytes) low = lowVariantMinLimitBytes;
  if (low > lowVariantMaxLimitBytes) low = lowVariantMaxLimitBytes;
  if (low > limitBytes) low = limitBytes;
  return low;
}

bool isLowVariant(String variant) => variant == cacheVariantLow128;

/// 同曲高槽优先级（仅用于迁移去重，orig 高于其它变体）。
int variantRank(String variant) {
  switch (variant) {
    case cacheVariantOrig:
      return 2;
    case cacheVariantLow128:
      return 0;
    default:
      return 1;
  }
}

/// 变体在缓存索引中的 key：原文件沿用 trackId，其它变体为 `<trackId>@<variant>`。
String cacheEntryKey(String trackId, String variant) {
  if (variant == cacheVariantOrig || variant.isEmpty) return trackId;
  return '$trackId@$variant';
}

/// 从缓存索引 key 还原曲目 ID。
String cacheTrackIdOf(String entryKey) {
  final at = entryKey.lastIndexOf('@');
  if (at <= 0) return entryKey;
  return entryKey.substring(0, at);
}

String _normalizeVariant(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return cacheVariantOrig;
  return value;
}

/// 单条缓存记录的元数据（序列化到 audio_cache/index.json）。
class CacheEntryInfo {
  const CacheEntryInfo({
    required this.file,
    required this.size,
    required this.ext,
    required this.createdAt,
    this.title = '',
    this.artist = '',
    this.variant = cacheVariantOrig,
    this.lastUsedAt = 0,
  });

  final String file;
  final int size;
  final String ext;
  final int createdAt;
  final String title;
  final String artist;
  final String variant;

  /// 最近一次命中/写入时间（毫秒时间戳）；旧索引缺失时回退 createdAt。
  final int lastUsedAt;

  int get lastUsedTimestamp => lastUsedAt > 0 ? lastUsedAt : createdAt;

  CacheEntryInfo copyWith({
    String? file,
    int? size,
    String? ext,
    int? createdAt,
    String? title,
    String? artist,
    String? variant,
    int? lastUsedAt,
  }) =>
      CacheEntryInfo(
        file: file ?? this.file,
        size: size ?? this.size,
        ext: ext ?? this.ext,
        createdAt: createdAt ?? this.createdAt,
        title: title ?? this.title,
        artist: artist ?? this.artist,
        variant: variant ?? this.variant,
        lastUsedAt: lastUsedAt ?? this.lastUsedAt,
      );

  factory CacheEntryInfo.fromJson(Map<String, dynamic> json) => CacheEntryInfo(
        file: (json['file'] ?? '').toString(),
        size: (json['size'] as num?)?.toInt() ?? 0,
        ext: (json['ext'] ?? '').toString(),
        createdAt: (json['created_at'] as num?)?.toInt() ?? 0,
        title: (json['title'] ?? '').toString(),
        artist: (json['artist'] ?? '').toString(),
        variant: _normalizeVariant((json['variant'] ?? '').toString()),
        lastUsedAt: (json['last_used_at'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'file': file,
        'size': size,
        'ext': ext,
        'created_at': createdAt,
        'title': title,
        'artist': artist,
        'variant': variant,
        'last_used_at': lastUsedAt,
      };
}

/// 单曲播放统计：播放次数与最近一次播放时间（毫秒时间戳）。
class TrackPlayStat {
  TrackPlayStat({this.playCount = 0, this.lastPlayedAt = 0});

  int playCount;
  int lastPlayedAt;

  factory TrackPlayStat.fromJson(Map<String, dynamic> json) => TrackPlayStat(
        playCount: (json['play_count'] as num?)?.toInt() ?? 0,
        lastPlayedAt: (json['last_played_at'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'play_count': playCount,
        'last_played_at': lastPlayedAt,
      };
}

/// 计算超出总上限时的淘汰顺序：
/// 1. 播放次数少的先删；
/// 2. 播放次数相同时，最久未播放（时间最老）的先删；
/// 3. 变体类型：高码率（orig）先淘汰，低码率（low128）后淘汰；
/// 4. 仍相同则最早缓存进本地的先删。
List<String> computeEvictionOrder(
  Map<String, CacheEntryInfo> entries,
  Map<String, TrackPlayStat> stats, {
  Set<String> protect = const <String>{},
}) {
  final ids = entries.keys.where((id) => !protect.contains(id)).toList();
  ids.sort((a, b) {
    final sa = stats[cacheTrackIdOf(a)];
    final sb = stats[cacheTrackIdOf(b)];
    final pa = sa?.playCount ?? 0;
    final pb = sb?.playCount ?? 0;
    if (pa != pb) return pa.compareTo(pb);
    final la = sa?.lastPlayedAt ?? 0;
    final lb = sb?.lastPlayedAt ?? 0;
    if (la != lb) return la.compareTo(lb);
    final aLow = isLowVariant(entries[a]!.variant);
    final bLow = isLowVariant(entries[b]!.variant);
    if (aLow != bLow) return aLow ? 1 : -1;
    final ca = entries[a]!.createdAt;
    final cb = entries[b]!.createdAt;
    if (ca != cb) return ca.compareTo(cb);
    return a.compareTo(b);
  });
  return ids;
}

/// 低码率独立配额超限时的淘汰顺序：仅低码率变体参与，
/// 播放次数少 → 最久未播放 → 最早缓存 → key。
List<String> computeLowEvictionOrder(
  Map<String, CacheEntryInfo> entries,
  Map<String, TrackPlayStat> stats, {
  Set<String> protect = const <String>{},
}) {
  final ids = entries.entries
      .where((e) => isLowVariant(e.value.variant) && !protect.contains(e.key))
      .map((e) => e.key)
      .toList();
  ids.sort((a, b) {
    final sa = stats[cacheTrackIdOf(a)];
    final sb = stats[cacheTrackIdOf(b)];
    final pa = sa?.playCount ?? 0;
    final pb = sb?.playCount ?? 0;
    if (pa != pb) return pa.compareTo(pb);
    final la = sa?.lastPlayedAt ?? 0;
    final lb = sb?.lastPlayedAt ?? 0;
    if (la != lb) return la.compareTo(lb);
    final ca = entries[a]!.createdAt;
    final cb = entries[b]!.createdAt;
    if (ca != cb) return ca.compareTo(cb);
    return a.compareTo(b);
  });
  return ids;
}

/// 已有同曲高码率原文件、且低码率变体超过 [ttlMs] 未命中时，返回应清理的
/// 低码率条目的 key；只有低码率没有原文件的条目不受 TTL 影响。
List<String> computeLowTtlCleanup(
  Map<String, CacheEntryInfo> entries, {
  required int nowMs,
  int ttlMs = lowVariantTtlMs,
  Set<String> protect = const <String>{},
}) {
  final out = <String>[];
  for (final e in entries.entries) {
    if (!isLowVariant(e.value.variant)) continue;
    if (protect.contains(e.key)) continue;
    final trackId = cacheTrackIdOf(e.key);
    if (!entries.containsKey(cacheEntryKey(trackId, cacheVariantOrig))) {
      continue;
    }
    if (nowMs - e.value.lastUsedTimestamp > ttlMs) out.add(e.key);
  }
  return out;
}

/// 缓存用量统计（供设置界面展示）。
class CacheStats {
  const CacheStats({
    required this.usedBytes,
    required this.limitBytes,
    required this.entryCount,
    required this.supported,
    this.rootPath = '',
    this.external = false,
    this.needsPermission = false,
    this.trackCount = 0,
    this.origCount = 0,
    this.lowCount = 0,
    this.lowBytes = 0,
    this.lowLimitBytes = 0,
  });

  final int usedBytes;
  final int limitBytes;
  final int entryCount;
  final bool supported;

  /// 去重后的曲目数（同一首歌高低码率共存时只计 1 首）。
  final int trackCount;
  final int origCount;
  final int lowCount;

  /// 低码率变体占用与独立配额。
  final int lowBytes;
  final int lowLimitBytes;

  /// 当前实际使用的缓存根目录（Android 正常为内部存储/Music/yue）。
  final String rootPath;

  /// 是否正使用公共目录（内部存储/Music/yue）。
  final bool external;

  /// 是否因缺少「所有文件访问」权限而暂存应用私有目录，可引导用户授权。
  final bool needsPermission;
}

/// 本地音频缓存抽象。
///
/// - 播放过的歌曲在后台缓存到本机磁盘，再次播放直接由本地文件提供；
/// - 超过容量上限时按 [computeEvictionOrder] 的规则自动淘汰旧歌；
/// - Web 等无本地磁盘的平台为 no-op 实现（supported = false）。
abstract class AudioCache extends ChangeNotifier {
  bool Function(String trackId)? _favoriteResolver;

  /// 设置收藏判定回调（由应用状态层绑定），缓存据此决定下载原码率还是
  /// 128K 省流版。
  void setFavoriteResolver(bool Function(String trackId)? resolver) {
    _favoriteResolver = resolver;
  }

  /// 曲目当前是否已收藏。
  bool isFavoriteTrack(String trackId) =>
      _favoriteResolver?.call(trackId) ?? false;

  bool get isSupported;

  CacheStats get stats;

  /// 记录一次播放（次数 +1、更新最近播放时间）并触发后台缓存。
  void recordPlayback(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider, {
    StreamPolicy? policy,
  });

  /// 为接下来要播放的曲目预取缓存（不写播放统计）；默认下一首，串行队列中
  /// 优先于普通后台缓存任务之前/之间按优先级调度。
  Future<void> prefetchUpcoming(
    List<Track> tracks,
    Future<TunnelClient?> Function() tunnelProvider, {
    StreamPolicy? policy,
  }) async {}

  /// 同步收藏曲目的原码率空闲下载：新收藏的曲目入队空闲任务，非收藏的
  /// 排队任务取消（已落盘的存量文件不主动删除）。
  void syncFavoriteOriginals(
    Iterable<Track> tracks,
    Future<TunnelClient?> Function() tunnelProvider, {
    StreamPolicy? policy,
  }) {}

  /// 取消全部排队的收藏原码率空闲下载（如退出登录/切换账号）。
  void clearIdleOriginals() {}

  /// 取消排队中的预取任务，并在分片边界中止正在进行的预取下载。
  void clearPrefetch() {}

  /// 是否已缓存该曲目的指定变体。
  bool hasVariant(String trackId, String variant) => false;

  /// 列出某曲目已缓存的变体。
  List<String> availableVariants(String trackId) => const <String>[];

  /// 返回已缓存文件的本地路径；未缓存返回 null。
  String? cachedPath(String trackId, {String variant = cacheVariantOrig}) =>
      null;

  /// 设置当前正在播放的曲目，淘汰时保护不被删除。
  void setNowPlaying(String? trackId);

  /// 通知当前是否正在播放音频；后台缓存下载据此在播放中片间限速，
  /// 避免整首下载抢占与播放共用的隧道带宽。
  void setPlaybackActive(bool active) {}

  /// 修改最大缓存上限（字节），立即按新上限清理并持久化。
  Future<void> setLimitBytes(int bytes);

  /// 按当前上限执行一次淘汰，返回删除的歌曲数。
  Future<int> enforceLimit();

  /// 删除全部缓存文件（保留播放统计）。
  Future<void> clear();

  /// 发起存储授权引导（Android 打开「所有文件访问」设置页）；返回是否成功打开。
  Future<bool> requestStorageAccess();

  /// 等待缓存初始化完成（幂等）；用于依赖索引/目录就绪的调用方。
  Future<void> ensureInitialized() async {}

  /// 重新检测存储权限与缓存目录（授权返回后调用），必要时切换目录。
  Future<void> reloadLocation();

  /// 通知系统媒体库扫描/移除公共目录下的文件（Android），
  /// 便于 Poweramp 等本地播放器发现缓存文件与导出的播放列表。
  Future<void> scanMediaFiles(List<String> paths);
}
