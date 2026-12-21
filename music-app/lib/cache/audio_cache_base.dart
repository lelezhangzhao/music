import 'package:flutter/foundation.dart';

import '../models/models.dart';
import '../services/tunnel_client.dart';
import '../stream/stream_policy.dart';

/// 默认本地缓存上限：50 GB。
const int defaultCacheLimitBytes = 50 * 1024 * 1024 * 1024;

/// 缓存变体标识：原文件与 128K 转码省流版。
const String cacheVariantOrig = 'orig';
const String cacheVariantLow128 = 'low128';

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
  });

  final String file;
  final int size;
  final String ext;
  final int createdAt;
  final String title;
  final String artist;
  final String variant;

  factory CacheEntryInfo.fromJson(Map<String, dynamic> json) => CacheEntryInfo(
        file: (json['file'] ?? '').toString(),
        size: (json['size'] as num?)?.toInt() ?? 0,
        ext: (json['ext'] ?? '').toString(),
        createdAt: (json['created_at'] as num?)?.toInt() ?? 0,
        title: (json['title'] ?? '').toString(),
        artist: (json['artist'] ?? '').toString(),
        variant: _normalizeVariant((json['variant'] ?? '').toString()),
      );

  Map<String, dynamic> toJson() => {
        'file': file,
        'size': size,
        'ext': ext,
        'created_at': createdAt,
        'title': title,
        'artist': artist,
        'variant': variant,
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

/// 计算超出上限时的默认淘汰顺序：
/// 1. 播放次数少的先删；
/// 2. 播放次数相同时，最久未播放（时间最老）的先删；
/// 3. 同一曲目的不同变体：优先淘汰原文件（体积大），保留省流变体；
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
    if (cacheTrackIdOf(a) == cacheTrackIdOf(b)) {
      final aOrig = entries[a]!.variant == cacheVariantOrig;
      final bOrig = entries[b]!.variant == cacheVariantOrig;
      if (aOrig != bOrig) return aOrig ? -1 : 1;
    }
    final ca = entries[a]!.createdAt;
    final cb = entries[b]!.createdAt;
    if (ca != cb) return ca.compareTo(cb);
    return a.compareTo(b);
  });
  return ids;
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
  });

  final int usedBytes;
  final int limitBytes;
  final int entryCount;
  final bool supported;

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
  bool get isSupported;

  CacheStats get stats;

  /// 记录一次播放（次数 +1、更新最近播放时间）并触发后台缓存。
  void recordPlayback(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider, {
    StreamPolicy? policy,
  });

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
