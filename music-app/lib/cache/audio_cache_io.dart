import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import '../services/tunnel_client.dart';
import '../stream/stream_policy.dart';
import 'audio_cache_base.dart';

const String _limitPrefsKey = 'audio_cache_limit_bytes';
const int _indexVersion = 3;

/// 与原生 StorageBridge 交互：公共缓存目录（内部存储/Music/yue）与授权状态。
const MethodChannel _storageChannel =
    MethodChannel('com.localmusic.music_app/storage');

/// 通过设置界面修改上限时的最低值，避免把缓存压到几乎不可用。
const int _minLimitBytes = 256 * 1024 * 1024;

/// 后台缓存下载各阶段超时：避免 P2P 流中途停滞时永久占用串行下载队列。
const Duration _tunnelTimeout = Duration(seconds: 15);
const Duration _requestTimeout = Duration(seconds: 30);
const Duration _chunkIdleTimeout = Duration(seconds: 30);

/// 后台缓存分片大小与播放中的片间节流间隔：
/// 通过 Range 分片下载，避免整首下载长期占满与播放共用的 P2P 隧道。
const int _downloadChunkBytes = 512 * 1024;
const Duration _downloadChunkDelay = Duration(milliseconds: 150);
const int _prefetchChunkBytes = 256 * 1024;
const Duration _prefetchChunkDelay = Duration(milliseconds: 300);

/// 缓存命中时更新 last_used_at 的最小间隔，避免每个 Range 请求都写索引。
const int _touchIntervalMs = 60 * 60 * 1000;

/// 预取时总缓存占用超过该比例则放弃，把剩余空间留给正在播放的曲目。
const double _prefetchUsageGuard = 0.95;

/// index.json 写入防抖：播放统计短时间连续变化时合并为一次落盘。
const Duration _saveDebounce = Duration(milliseconds: 500);

/// 播放统计保留的最大条目数（按最近播放时间保留最新），避免 index.json 无限增长。
const int _maxStatsEntries = 200;

/// 平台无关入口：原生端创建真实磁盘缓存并异步初始化。
AudioCache createAudioCache() {
  final cache = IoAudioCache();
  unawaited(cache.ensureInitialized());
  return cache;
}

/// 原生端本地音频缓存：
///
/// - 目录：Android 优先 `内部存储/Music/yue/`（需「所有文件访问」权限），
///   未授权时回退 `<应用支持目录>/audio_cache/`；文件按「歌手 - 歌名.ext」
///   命名（重名追加序号），索引与播放统计落在 `index.json`；
/// - 播放时后台经 P2P 隧道分片拉取整首写入临时 `.part`（播放中片间限速
///   让出带宽），校验完整后原子转正；
/// - `/stream/{id}` 命中缓存时由 [tryServe] 直接提供 HTTP Range 响应；
/// - 公共目录下的缓存文件会通知系统媒体库扫描，便于 Poweramp 等播放器收录；
/// - 超过上限时按「播放次数最少 → 最久未播放 → 最早缓存」淘汰。
class IoAudioCache extends AudioCache {
  IoAudioCache({
    Directory? directory,
    int? initialLimitBytes,
    int Function()? nowMs,
    int Function(int limitBytes)? lowLimitResolver,
  })  : _injectedDir = directory,
        _injectedLimit = initialLimitBytes,
        _injectedNowMs = nowMs,
        _injectedLowLimitResolver = lowLimitResolver;

  /// 仅测试注入用：指定缓存根目录 / 初始上限 / 当前时间源 / 低码率配额计算。
  final Directory? _injectedDir;
  final int? _injectedLimit;
  final int Function()? _injectedNowMs;
  final int Function(int limitBytes)? _injectedLowLimitResolver;

  int _nowMs() => _injectedNowMs?.call() ??
      DateTime.now().millisecondsSinceEpoch;

  int _lowLimitBytes() =>
      (_injectedLowLimitResolver ?? lowVariantLimitBytesFor)(_limitBytes);

  Directory? _supportDir;
  Directory? _rootDir;
  Directory? _filesDir;
  File? _indexFile;
  SharedPreferences? _prefs;
  bool _supported = false;
  bool _initializing = false;
  bool _disposed = false;
  bool _external = false;
  bool _needsPermission = false;
  Future<void>? _reloadFuture;

  /// 索引读入完成（可查询/命中缓存）；启动对账与清理仍可在后台继续。
  final Completer<void> _readyCompleter = Completer<void>();

  /// 完整初始化（索引 + 对账 + 清理）结束。
  final Completer<void> _initCompleter = Completer<void>();

  int _limitBytes = defaultCacheLimitBytes;
  int _usedBytes = 0;
  int _epoch = 0;
  int _loadedIndexVersion = _indexVersion;
  String? _nowPlayingId;
  bool _playbackActive = false;

  final Map<String, CacheEntryInfo> _entries = <String, CacheEntryInfo>{};
  final Map<String, TrackPlayStat> _stats = <String, TrackPlayStat>{};

  final LinkedHashMap<String, Track> _queue = LinkedHashMap<String, Track>();
  final Map<String, Future<TunnelClient?> Function()> _providers =
      <String, Future<TunnelClient?> Function()>{};
  final Map<String, String> _queueVariants = <String, String>{};
  final Map<String, String> _queueModes = <String, String>{};
  final Map<String, int> _queuePriorities = <String, int>{};

  /// 收藏曲目原码率的空闲下载：仅在未播放/暂停时调度，播放开始后挂起。
  final Set<String> _queueIdle = <String>{};
  int _idleGeneration = 0;

  /// 下一首预取独立队列；[_pump] 综合优先级与普通队列串行调度。
  final LinkedHashMap<String, Track> _prefetchQueue = LinkedHashMap<String, Track>();
  final Map<String, Future<TunnelClient?> Function()> _prefetchProviders =
      <String, Future<TunnelClient?> Function()>{};
  final Map<String, String> _prefetchVariants = <String, String>{};
  final Map<String, String> _prefetchModes = <String, String>{};
  final Map<String, int> _prefetchPriorities = <String, int>{};
  final Set<String> _prefetchDesired = <String>{};
  int _prefetchGeneration = 0;
  String? _activePrefetchKey;
  final Set<String> _scheduled = <String>{};
  bool _pumping = false;
  Future<void> _saveChain = Future<void>.value();
  Timer? _saveTimer;

  @override
  bool get isSupported => _supported;

  @override
  CacheStats get stats {
    var origCount = 0;
    var lowCount = 0;
    var lowBytes = 0;
    final trackIds = <String>{};
    for (final e in _entries.entries) {
      trackIds.add(cacheTrackIdOf(e.key));
      if (isLowVariant(e.value.variant)) {
        lowCount++;
        lowBytes += e.value.size;
      } else {
        origCount++;
      }
    }
    return CacheStats(
      usedBytes: _usedBytes,
      limitBytes: _limitBytes,
      entryCount: _entries.length,
      supported: _supported,
      rootPath: _rootDir?.path ?? '',
      external: _external,
      needsPermission: _needsPermission,
      trackCount: trackIds.length,
      origCount: origCount,
      lowCount: lowCount,
      lowBytes: lowBytes,
      lowLimitBytes: _lowLimitBytes(),
    );
  }

  /// 初始化：读取索引、校正文件、执行一次超限清理。
  @override
  Future<void> ensureInitialized() async {
    if (_initCompleter.isCompleted) return;
    if (_initializing) {
      await _initCompleter.future;
      return;
    }
    _initializing = true;
    try {
      _supportDir = _injectedDir ?? await getApplicationSupportDirectory();
      try {
        _prefs = await SharedPreferences.getInstance();
      } catch (_) {
        _prefs = null;
      }
      if (_injectedLimit != null) {
        _limitBytes = _injectedLimit;
      } else {
        _limitBytes = _prefs?.getInt(_limitPrefsKey) ?? defaultCacheLimitBytes;
        if (_limitBytes < _minLimitBytes) _limitBytes = _minLimitBytes;
      }
      await _setupLocation(initial: true);
      debugPrint('audio cache initialized supported=$_supported '
          'root=${_rootDir?.path ?? ''} external=$_external '
          'needsPermission=$_needsPermission limit=$_limitBytes '
          'entries=${_entries.length} used=$_usedBytes');
    } catch (e) {
      debugPrint('audio cache init failed: $e');
      _supported = false;
      _filesDir = null;
      _indexFile = null;
      _rootDir = null;
    } finally {
      _initializing = false;
      if (!_readyCompleter.isCompleted) _readyCompleter.complete();
      if (!_initCompleter.isCompleted) _initCompleter.complete();
      _notify();
    }
  }

  Future<_StorageInfo> _queryStorage() async {
    try {
      final res = await _storageChannel
          .invokeMapMethod<String, dynamic>('getCacheDirInfo');
      if (res == null) return const _StorageInfo();
      return _StorageInfo(
        publicPath: (res['public_path'] as String?) ?? '',
        granted: res['granted'] == true,
      );
    } catch (_) {
      return const _StorageInfo();
    }
  }

  /// 选择并初始化缓存目录：优先「内部存储/Music/yue」（需所有文件访问权限），
  /// 未授权或不可写时回退到应用私有目录。
  Future<void> _setupLocation({required bool initial}) async {
    final supportDir = _supportDir;
    if (supportDir == null) return;
    final oldRootPath = _rootDir?.path;

    var external = false;
    var needsPermission = false;
    var publicPath = '';
    if (_injectedDir == null && Platform.isAndroid) {
      final info = await _queryStorage();
      publicPath = info.publicPath;
      if (publicPath.isNotEmpty && info.granted) {
        external = true;
      } else if (publicPath.isNotEmpty) {
        needsPermission = true;
      }
    }

    var rootPath = external ? publicPath : '${supportDir.path}/audio_cache';
    if (!initial && _supported && rootPath == oldRootPath) {
      _external = external;
      _needsPermission = needsPermission;
      _notify();
      return;
    }
    if (!initial && _supported) {
      // 切换目录：丢弃队列并清空旧目录的内存索引。
      _epoch++;
      _prefetchGeneration++;
      _clearQueueMaps();
      _entries.clear();
      _usedBytes = 0;
    }

    late Directory root;
    late Directory filesDir;
    try {
      root = Directory(rootPath);
      filesDir = Directory('${root.path}/files');
      await filesDir.create(recursive: true);
    } catch (e) {
      if (!external) rethrow;
      debugPrint('audio cache external dir unavailable ($rootPath): $e');
      external = false;
      needsPermission = true;
      rootPath = '${supportDir.path}/audio_cache';
      root = Directory(rootPath);
      filesDir = Directory('${root.path}/files');
      await filesDir.create(recursive: true);
    }
    _rootDir = root;
    _filesDir = filesDir;
    _indexFile = File('${root.path}/index.json');
    _external = external;
    _needsPermission = needsPermission;
    _supported = true;

    await _loadIndex();
    // 索引读入后立即可查询/命中；逐个文件的启动对账与超限清理放到后台继续，
    // 避免缓存文件多时阻塞起播判断。
    if (!_readyCompleter.isCompleted) _readyCompleter.complete();
    await _reconcile();
    await _enforceInternal();
    if (!initial &&
        oldRootPath != null &&
        oldRootPath != rootPath &&
        oldRootPath != publicPath) {
      await _cleanupOldRoot(oldRootPath);
    }
  }

  /// 目录切换成功后清理旧的私有缓存（仅限应用自己的 audio_cache）。
  Future<void> _cleanupOldRoot(String oldRootPath) async {
    try {
      final oldFiles = Directory('$oldRootPath/files');
      if (await oldFiles.exists()) {
        await for (final entity in oldFiles.list()) {
          if (entity is! File) continue;
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
      final oldIndex = File('$oldRootPath/index.json');
      if (await oldIndex.exists()) {
        try {
          await oldIndex.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  @override
  Future<bool> requestStorageAccess() async {
    if (_injectedDir != null || !Platform.isAndroid) return false;
    try {
      final ok = await _storageChannel.invokeMethod<bool>('requestAccess');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> reloadLocation() {
    final existing = _reloadFuture;
    if (existing != null) return existing;
    final future = _reloadLocationInternal().whenComplete(() {
      _reloadFuture = null;
    });
    _reloadFuture = future;
    return future;
  }

  Future<void> _reloadLocationInternal() async {
    await _readyCompleter.future;
    if (_disposed || _injectedDir != null || !Platform.isAndroid) return;
    if (_supportDir == null) return;
    try {
      await _setupLocation(initial: false);
      debugPrint('audio cache location reloaded '
          'root=${_rootDir?.path ?? ''} external=$_external '
          'needsPermission=$_needsPermission '
          'entries=${_entries.length} used=$_usedBytes');
    } catch (e) {
      debugPrint('audio cache reload location failed: $e');
    }
    _notify();
  }

  @override
  Future<void> scanMediaFiles(List<String> paths) async {
    if (paths.isEmpty || _injectedDir != null || !Platform.isAndroid) return;
    if (!_external) return;
    try {
      await _storageChannel.invokeMethod<bool>('scanFiles', {
        'paths': paths,
      });
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // 索引与落盘
  // ---------------------------------------------------------------------------

  Future<void> _loadIndex() async {
    _loadedIndexVersion = _indexVersion;
    final indexFile = _indexFile;
    if (indexFile == null) return;
    try {
      if (!await indexFile.exists()) return;
      final raw = await indexFile.readAsString();
      if (raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      _loadedIndexVersion = (decoded['version'] as num?)?.toInt() ?? 1;
      final entriesRaw = decoded['entries'];
      if (entriesRaw is Map) {
        entriesRaw.forEach((key, value) {
          if (value is Map) {
            try {
              final entry =
                  CacheEntryInfo.fromJson(value.cast<String, dynamic>());
              // 旧索引/损坏 key 归属到规范化的变体 key，避免重复槽位。
              final rawKey = key.toString();
              final canonical =
                  cacheEntryKey(cacheTrackIdOf(rawKey), entry.variant);
              final existing = _entries[canonical];
              if (existing == null ||
                  variantRank(entry.variant) > variantRank(existing.variant)) {
                _entries[canonical] = entry;
              }
            } catch (_) {}
          }
        });
      }
      final statsRaw = decoded['stats'];
      if (statsRaw is Map) {
        statsRaw.forEach((key, value) {
          if (value is Map) {
            try {
              _stats[key.toString()] =
                  TrackPlayStat.fromJson(value.cast<String, dynamic>());
            } catch (_) {}
          }
        });
      }
      _trimStats();
    } catch (e) {
      debugPrint('audio cache load index failed: $e');
    }
  }

  /// 启动对账：移除索引里已不存在的文件、清理残留 .part。
  /// 不认识的普通文件可能是用户/其它应用放入的，保留不删。
  Future<void> _reconcile() async {
    final filesDir = _filesDir;
    if (filesDir == null) return;
    // 旧版本索引在读入后立即升级落盘（v3 引入 low_max_bytes 与 last_used_at）。
    var changed = _loadedIndexVersion < _indexVersion;
    final invalid = <String>[];
    final scanPaths = <String>{};

    for (final id in _entries.keys.toList()) {
      var entry = _entries[id]!;
      try {
        final file = File('${filesDir.path}/${entry.file}');
        if (entry.file.isEmpty || !await file.exists()) {
          invalid.add(id);
          continue;
        }
        // 旧版本按 <trackId>.<ext> 命名，启动时迁移为「歌手 - 歌名.ext」，
        // 方便 Poweramp 等本地播放器在文件列表中识别。
        final legacyName =
            '${_safeId(cacheTrackIdOf(id))}.${_safeExt(entry.ext)}';
        if (entry.file == legacyName) {
          final friendly = await _pickFileName(
            filesDir,
            id,
            entry.artist,
            entry.title,
            entry.ext,
            ownFile: entry.file,
            variant: entry.variant,
          );
          if (friendly != entry.file) {
            try {
              await file.rename('${filesDir.path}/$friendly');
              scanPaths.add(file.path);
              scanPaths.add('${filesDir.path}/$friendly');
              entry = CacheEntryInfo(
                file: friendly,
                size: entry.size,
                ext: entry.ext,
                createdAt: entry.createdAt,
                title: entry.title,
                artist: entry.artist,
                variant: entry.variant,
                lastUsedAt: entry.lastUsedAt,
              );
              _entries[id] = entry;
              changed = true;
            } catch (_) {}
          }
        }
        final current = File('${filesDir.path}/${entry.file}');
        final len = await current.length();
        if (len != entry.size) {
          _entries[id] = entry.copyWith(size: len);
          changed = true;
        }
      } catch (_) {
        invalid.add(id);
      }
    }
    for (final id in invalid) {
      _entries.remove(id);
      changed = true;
    }

    try {
      await for (final entity in filesDir.list()) {
        if (entity is! File) continue;
        final segments = entity.uri.pathSegments;
        final name = segments.isEmpty ? '' : segments.last;
        // 只清理残留的 .part 临时文件，不认识的普通文件一律保留。
        if (!name.endsWith('.part')) continue;
        try {
          await entity.delete();
          changed = true;
        } catch (_) {}
      }
    } catch (_) {}

    _recomputeUsed();
    if (changed) await _save();
    if (scanPaths.isNotEmpty) unawaited(scanMediaFiles(scanPaths.toList()));
  }

  void _recomputeUsed() {
    var sum = 0;
    for (final entry in _entries.values) {
      sum += entry.size;
    }
    _usedBytes = sum;
    if (_usedBytes < 0) _usedBytes = 0;
  }

  Future<void> _save() {
    _saveTimer?.cancel();
    _saveTimer = null;
    final next = _saveChain.then((_) => _writeIndex()).catchError((Object e) {
      debugPrint('audio cache save failed: $e');
    });
    _saveChain = next;
    return next;
  }

  /// 延迟合并写入索引（主要用于高频的播放统计更新）。
  void _scheduleSave() {
    if (_disposed || !_supported) return;
    if (_saveTimer?.isActive ?? false) return;
    _saveTimer = Timer(_saveDebounce, () {
      _saveTimer = null;
      if (_disposed || !_supported) return;
      unawaited(_save());
    });
  }

  /// 按最近播放时间保留最新的统计条目，淘汰更旧的记录。
  void _trimStats() {
    if (_stats.length <= _maxStatsEntries) return;
    final ordered = _stats.entries.toList()
      ..sort((a, b) => b.value.lastPlayedAt.compareTo(a.value.lastPlayedAt));
    for (final entry in ordered.skip(_maxStatsEntries)) {
      _stats.remove(entry.key);
    }
  }

  Future<void> _writeIndex() async {
    final indexFile = _indexFile;
    if (indexFile == null || !_supported) return;
    final payload = jsonEncode(<String, dynamic>{
      'version': _indexVersion,
      'low_max_bytes': _lowLimitBytes(),
      'entries': <String, dynamic>{
        for (final e in _entries.entries) e.key: e.value.toJson(),
      },
      'stats': <String, dynamic>{
        for (final s in _stats.entries) s.key: s.value.toJson(),
      },
    });
    final tmp = File('${indexFile.path}.tmp');
    try {
      await tmp.writeAsString(payload, flush: true);
      await tmp.rename(indexFile.path);
    } catch (e) {
      debugPrint('audio cache write index failed: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // 播放统计与后台缓存
  // ---------------------------------------------------------------------------

  @override
  void setNowPlaying(String? trackId) {
    _nowPlayingId = trackId;
  }

  @override
  void setPlaybackActive(bool active) {
    final wasActive = _playbackActive;
    _playbackActive = active;
    if (!active && wasActive) {
      // 暂停/停止后恢复收藏原码率的空闲下载。
      unawaited(_pump());
    }
  }

  @override
  void recordPlayback(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider, {
    StreamPolicy? policy,
  }) {
    unawaited(() async {
      await _readyCompleter.future;
      if (!_supported) return;
      final stat = _stats[track.id] ??= TrackPlayStat();
      stat.playCount += 1;
      stat.lastPlayedAt = _nowMs();
      _trimStats();
      _scheduleSave();
      _prepareCurrentPlayback(track);
      _enqueuePlayback(track, tunnelProvider, policy);
    }());
  }

  /// 非收藏曲目的缓存变体：重曲目只缓存 128K 省流版，本身 ≤192K 的轻曲目
  /// 直接缓存原文件（码率已接近 128K，无需二次转码）。
  List<String> _nonFavoriteVariants(Track track) {
    if (StreamPolicy.trackNeedsLow(track)) {
      return const <String>[cacheVariantLow128];
    }
    return const <String>[cacheVariantOrig];
  }

  /// 新曲开始播放时整理后台缓存队列：
  /// - 丢弃其它曲目排队的普通缓存任务（收藏空闲任务保留）；
  /// - 清空旧预取窗口，当前曲目的排队预取任务由随后入队按当前优先级重建；
  /// - 正在进行的预取若属于其它曲目，在分片边界中止。
  void _prepareCurrentPlayback(Track currentTrack) {
    final staleQueueKeys = _queue.keys
        .where((key) =>
            cacheTrackIdOf(key) != currentTrack.id && !_queueIdle.contains(key))
        .toList();
    for (final key in staleQueueKeys) {
      _removeQueuedTask(key);
    }

    for (final key in _prefetchQueue.keys.toList()) {
      _prefetchQueue.remove(key);
      _prefetchProviders.remove(key);
      _prefetchVariants.remove(key);
      _prefetchModes.remove(key);
      _prefetchPriorities.remove(key);
      _scheduled.remove(key);
    }
    _prefetchDesired.clear();

    final active = _activePrefetchKey;
    if (active != null && cacheTrackIdOf(active) != currentTrack.id) {
      _prefetchGeneration++;
    }
  }

  void _enqueuePlayback(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider,
    StreamPolicy? policy,
  ) {
    final mode = (policy?.relay ?? false) ? 'relay' : '';
    if (isFavoriteTrack(track.id)) {
      // 收藏曲目只下载原码率，且仅在空闲时下载。
      _enqueueOrigOnIdle(track, tunnelProvider, policy: policy);
      return;
    }
    for (final variant in _nonFavoriteVariants(track)) {
      _enqueueVariant(
        track,
        tunnelProvider,
        variant: variant,
        mode: mode,
        prefetch: false,
        priority: isLowVariant(variant) ? 0 : 1,
      );
    }
  }

  void _enqueueOrigOnIdle(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider, {
    StreamPolicy? policy,
  }) {
    final entryKey = cacheEntryKey(track.id, cacheVariantOrig);
    if (_entries.containsKey(entryKey) || _scheduled.contains(entryKey)) return;
    final mode = (policy?.relay ?? false) ? 'relay' : '';
    _enqueueVariant(
      track,
      tunnelProvider,
      variant: cacheVariantOrig,
      mode: mode,
      prefetch: false,
      priority: 4,
      idle: true,
    );
  }

  @override
  void syncFavoriteOriginals(
    Iterable<Track> tracks,
    Future<TunnelClient?> Function() tunnelProvider, {
    StreamPolicy? policy,
  }) {
    unawaited(() async {
      await _readyCompleter.future;
      if (!_supported || _disposed) return;
      // 已取消收藏的排队空闲任务直接移除（已落盘的存量文件不主动删除）。
      for (final key in _queueIdle.toList()) {
        if (!isFavoriteTrack(cacheTrackIdOf(key))) _removeQueuedTask(key);
      }
      for (final track in tracks) {
        if (!isFavoriteTrack(track.id)) continue;
        _enqueueOrigOnIdle(track, tunnelProvider, policy: policy);
      }
    }());
  }

  @override
  void clearIdleOriginals() {
    for (final key in _queueIdle.toList()) {
      _removeQueuedTask(key);
    }
    _idleGeneration++;
  }

  void _removeQueuedTask(String key) {
    _queue.remove(key);
    _providers.remove(key);
    _queueVariants.remove(key);
    _queueModes.remove(key);
    _queuePriorities.remove(key);
    _queueIdle.remove(key);
    _scheduled.remove(key);
  }

  @override
  Future<void> prefetchUpcoming(
    List<Track> tracks,
    Future<TunnelClient?> Function() tunnelProvider, {
    StreamPolicy? policy,
  }) async {
    await _readyCompleter.future;
    if (!_supported || _disposed) return;
    final mode = (policy?.relay ?? false) ? 'relay' : '';
    final desired = <String>{};
    final plan = <MapEntry<Track, String>>[];
    for (final track in tracks.take(1)) {
      // 收藏曲目的原码率由空闲队列负责，预取只服务非收藏的 128K 省流。
      if (isFavoriteTrack(track.id)) continue;
      for (final variant in _nonFavoriteVariants(track)) {
        final key = cacheEntryKey(track.id, variant);
        if (_entries.containsKey(key)) continue;
        desired.add(key);
        plan.add(MapEntry<Track, String>(track, variant));
      }
    }
    _prefetchDesired
      ..clear()
      ..addAll(desired);
    // 移除不再需要的排队预取任务；当前播放曲目的任务继续保留。
    final removeKeys = <String>[];
    for (final key in _prefetchQueue.keys) {
      if (desired.contains(key)) continue;
      if (cacheTrackIdOf(key) == _nowPlayingId) continue;
      removeKeys.add(key);
    }
    for (final key in removeKeys) {
      _prefetchQueue.remove(key);
      _prefetchProviders.remove(key);
      _prefetchVariants.remove(key);
      _prefetchModes.remove(key);
      _prefetchPriorities.remove(key);
      _scheduled.remove(key);
    }
    // 正在执行的预取若已不再需要且不是当前曲目：在分片边界中止。
    final active = _activePrefetchKey;
    if (active != null &&
        !desired.contains(active) &&
        cacheTrackIdOf(active) != _nowPlayingId) {
      _prefetchGeneration++;
    }
    for (final item in plan) {
      final track = item.key;
      final variant = item.value;
      final key = cacheEntryKey(track.id, variant);
      if (_prefetchQueue.containsKey(key)) continue;
      if (_entries.containsKey(key) || _scheduled.contains(key)) continue;
      _enqueueVariant(
        track,
        tunnelProvider,
        variant: variant,
        mode: mode,
        prefetch: true,
        priority: isLowVariant(variant) ? 2 : 3,
      );
    }
    unawaited(_pump());
  }

  @override
  void clearPrefetch() {
    final removed = _prefetchQueue.keys.toList();
    for (final key in removed) {
      _prefetchQueue.remove(key);
      _prefetchProviders.remove(key);
      _prefetchVariants.remove(key);
      _prefetchModes.remove(key);
      _prefetchPriorities.remove(key);
      _scheduled.remove(key);
    }
    _prefetchDesired.clear();
    if (removed.isNotEmpty || _activePrefetchKey != null) {
      _prefetchGeneration++;
    }
  }

  void _enqueueVariant(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider, {
    required String variant,
    required String mode,
    required bool prefetch,
    required int priority,
    bool idle = false,
  }) {
    final entryKey = cacheEntryKey(track.id, variant);
    if (_entries.containsKey(entryKey)) return;
    if (_scheduled.contains(entryKey)) return;
    _scheduled.add(entryKey);
    if (idle) _queueIdle.add(entryKey);
    if (prefetch) {
      _prefetchQueue[entryKey] = track;
      _prefetchProviders[entryKey] = tunnelProvider;
      _prefetchVariants[entryKey] = variant;
      _prefetchModes[entryKey] = mode;
      _prefetchPriorities[entryKey] = priority;
    } else {
      _queue[entryKey] = track;
      _providers[entryKey] = tunnelProvider;
      _queueVariants[entryKey] = variant;
      _queueModes[entryKey] = mode;
      _queuePriorities[entryKey] = priority;
    }
    unawaited(_pump());
  }

  String? _pickNextTaskKey() {
    String? best;
    var bestPriority = 1 << 30;
    for (final key in _queue.keys) {
      if (_playbackActive && _queueIdle.contains(key)) continue;
      final p = _queuePriorities[key] ?? 1;
      if (p < bestPriority) {
        bestPriority = p;
        best = key;
      }
    }
    for (final key in _prefetchQueue.keys) {
      final p = _prefetchPriorities[key] ?? 3;
      if (p < bestPriority) {
        bestPriority = p;
        best = key;
      }
    }
    return best;
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (_queue.isNotEmpty || _prefetchQueue.isNotEmpty) {
        final key = _pickNextTaskKey();
        if (key == null) break;
        final isPrefetch = _prefetchQueue.containsKey(key);
        final Track track;
        final Future<TunnelClient?> Function()? provider;
        final String variant;
        final String mode;
        final int priority;
        final bool isIdle;
        if (isPrefetch) {
          isIdle = false;
          track = _prefetchQueue.remove(key)!;
          provider = _prefetchProviders.remove(key);
          variant = _prefetchVariants.remove(key) ?? cacheVariantOrig;
          mode = _prefetchModes.remove(key) ?? '';
          priority = _prefetchPriorities.remove(key) ?? 3;
        } else {
          isIdle = _queueIdle.remove(key);
          track = _queue.remove(key)!;
          provider = _providers.remove(key);
          variant = _queueVariants.remove(key) ?? cacheVariantOrig;
          mode = _queueModes.remove(key) ?? '';
          priority = _queuePriorities.remove(key) ?? 1;
        }
        final generation = _prefetchGeneration;
        final idleGeneration = _idleGeneration;
        var pausedByPlayback = false;
        if (isPrefetch) _activePrefetchKey = key;
        try {
          if (provider != null) {
            pausedByPlayback = await _downloadVariant(
              track,
              key,
              variant,
              mode,
              provider,
              isPrefetch: isPrefetch,
              idle: isIdle,
              isCancelled: isIdle
                  ? () =>
                      _idleGeneration != idleGeneration ||
                      !isFavoriteTrack(track.id)
                  : isPrefetch
                      ? () => generation != _prefetchGeneration
                      : () {
                          final nowPlaying = _nowPlayingId;
                          return nowPlaying != null &&
                              nowPlaying.isNotEmpty &&
                              track.id != nowPlaying;
                        },
            );
          }
        } catch (e) {
          debugPrint('audio cache download failed ${track.id}: $e');
        } finally {
          if (isPrefetch && _activePrefetchKey == key) {
            _activePrefetchKey = null;
          }
          final stillQueued =
              _queue.containsKey(key) || _prefetchQueue.containsKey(key);
          if (!stillQueued) {
            _scheduled.remove(key);
            // 预取被新一轮调度/清理取消，但该条仍在最新预取窗口内：重新排队，
            // 避免旧任务恰好在取消边界结束时漏掉新的下一首预取。
            if (isPrefetch &&
                provider != null &&
                generation != _prefetchGeneration &&
                _entries[key] == null &&
                _prefetchDesired.contains(key)) {
              _enqueueVariant(
                track,
                provider,
                variant: variant,
                mode: mode,
                prefetch: true,
                priority: priority,
              );
            } else if (isIdle &&
                pausedByPlayback &&
                provider != null &&
                _entries[key] == null &&
                idleGeneration == _idleGeneration &&
                isFavoriteTrack(track.id)) {
              // 播放开始而挂起的收藏原文件任务，在暂停/未播放时重新入队。
              _enqueueVariant(
                track,
                provider,
                variant: variant,
                mode: mode,
                prefetch: false,
                priority: priority,
                idle: true,
              );
            }
          }
        }
      }
    } finally {
      _pumping = false;
    }
  }

  /// 清理普通队列与预取队列的全部任务（用于 clear / 切换目录）。
  void _clearQueueMaps() {
    _queue.clear();
    _providers.clear();
    _queueVariants.clear();
    _queueModes.clear();
    _queuePriorities.clear();
    _queueIdle.clear();
    _idleGeneration++;
    _prefetchQueue.clear();
    _prefetchProviders.clear();
    _prefetchVariants.clear();
    _prefetchModes.clear();
    _prefetchPriorities.clear();
    _prefetchDesired.clear();
    _scheduled.clear();
  }

  /// 下载并落盘单个变体。
  ///
  /// 返回 true 表示这是一条收藏原码率的空闲任务，因开始播放而主动挂起，
  /// 需要等暂停/未播放时重新入队；其余情况（完成、失败、取消）返回 false。
  Future<bool> _downloadVariant(
    Track track,
    String entryKey,
    String variant,
    String mode,
    Future<TunnelClient?> Function() tunnelProvider, {
    bool isPrefetch = false,
    bool idle = false,
    bool Function()? isCancelled,
  }) async {
    if (!_supported) return false;
    if (_entries.containsKey(entryKey)) return false;
    final isLow = variant == cacheVariantLow128;
    if (!isLow && track.size > _limitBytes) return false;
    if (isPrefetch) {
      if (_usedBytes >= (_limitBytes * _prefetchUsageGuard).round()) {
        return false;
      }
      final estimate = isLow
          ? (track.duration > 0 ? track.duration * 16000 : 0)
          : track.size;
      if (estimate > _limitBytes) return false;
    }
    if (isCancelled?.call() ?? false) return false;
    if (idle && _playbackActive) return true;
    final filesDir = _filesDir;
    if (filesDir == null) return false;
    final epoch = _epoch;

    // 按元数据大小预估并预先腾出空间（low 变体大小未知，转正后再按实际大小清理）
    if (!isLow && track.size > 0) {
      await _makeRoomFor(track.size, protectKey: entryKey);
    }
    if (idle && _playbackActive) return true;

    TunnelClient? tunnel;
    try {
      tunnel = await tunnelProvider().timeout(_tunnelTimeout);
    } catch (_) {
      tunnel = null;
    }
    if (tunnel == null || tunnel.isClosed) return false;

    final safeId = _safeId(track.id);
    final tmp = File('${filesDir.path}/${isLow ? '$safeId.low' : safeId}.part');
    final extraHeaders = <String, String>{
      'x-stream-quality': isLow ? 'low' : 'orig',
      if (mode.isNotEmpty) 'x-stream-mode': mode,
      if (isLow || isPrefetch || idle) 'priority': 'background',
      if (isLow) 'flow-window': '65536',
    };
    var pausedByPlayback = false;
    final outcome = await _downloadToTemp(
      tunnel: tunnel,
      path: '/stream/${Uri.encodeComponent(track.id)}',
      tmp: tmp,
      metadataSize: isLow ? 0 : track.size,
      epoch: epoch,
      extraHeaders: extraHeaders,
      requireVariant: isLow ? 'low' : null,
      disallowVariant: isLow ? null : 'low',
      chunkBytes: isPrefetch ? _prefetchChunkBytes : _downloadChunkBytes,
      isPrefetch: isPrefetch,
      isCancelled: isCancelled,
      stopWhenPlaybackActive: idle,
      onPlaybackPause: () => pausedByPlayback = true,
    );
    if (outcome == null ||
        epoch != _epoch ||
        (isCancelled?.call() ?? false)) {
      await _deleteIfExists(tmp);
      return pausedByPlayback;
    }

    final ext =
        isLow ? (outcome.ext.isEmpty ? 'mp3' : outcome.ext) : track.ext;
    final fileName = await _pickFileName(
      filesDir,
      entryKey,
      track.artist,
      track.title,
      ext,
      variant: variant,
    );
    try {
      final dest = File('${filesDir.path}/$fileName');
      if (await dest.exists()) await dest.delete();
      await tmp.rename(dest.path);
      if (epoch != _epoch || (isCancelled?.call() ?? false)) {
        // 下载期间发生了 clear()/目录切换/预取取消：不要留下孤儿文件与索引项。
        await _deleteIfExists(dest);
        return false;
      }

      final old = _entries.remove(entryKey);
      if (old != null) _usedBytes -= old.size;
      final now = _nowMs();
      _entries[entryKey] = CacheEntryInfo(
        file: fileName,
        size: outcome.written,
        ext: ext,
        createdAt: now,
        title: track.title,
        artist: track.artist,
        variant: variant,
        lastUsedAt: now,
      );
      _usedBytes += outcome.written;
      if (_usedBytes < 0) _usedBytes = 0;
      await _save();
      unawaited(scanMediaFiles([dest.path]));
      await _enforceInternal();
      _notify();
      debugPrint(
        'audio cache stored $entryKey size=${outcome.written} variant=$variant',
      );
    } catch (e) {
      await _deleteIfExists(tmp);
      debugPrint('audio cache store failed $entryKey: $e');
    }
    return false;
  }

  /// 将曲目分片下载到临时文件；成功返回写入字节数，失败返回 null。
  ///
  /// 通过 Range 分片拉取：每片独立请求，播放中片间让出带宽；若对端不支持
  /// Range（返回 200）则回退为整首流式下载。完整性优先以服务端总长度为准，
  /// 缺失时回退到曲目元数据大小，两者都无法确定时放弃缓存，避免半截文件转正。
  Future<_DownloadOutcome?> _downloadToTemp({
    required TunnelClient tunnel,
    required String path,
    required File tmp,
    required int metadataSize,
    required int epoch,
    Map<String, String> extraHeaders = const <String, String>{},
    String? requireVariant,
    String? disallowVariant,
    int chunkBytes = _downloadChunkBytes,
    bool isPrefetch = false,
    bool stopWhenPlaybackActive = false,
    void Function()? onPlaybackPause,
    bool Function()? isCancelled,
  }) async {
    var total = metadataSize > 0 ? metadataSize : 0;
    if (total > _limitBytes) return null;
    IOSink? sink;
    var written = 0;
    var offset = 0;
    var ext = '';
    bool canceled() =>
        epoch != _epoch || _disposed || (isCancelled?.call() ?? false);
    try {
      sink = tmp.openWrite();
      while (true) {
        if (canceled()) return null;
        // 空闲任务遇到播放开始：在分片边界挂起，把隧道带宽让给播放。
        if (stopWhenPlaybackActive && _playbackActive) {
          onPlaybackPause?.call();
          return null;
        }
        final requestEnd = total > 0
            ? (offset + chunkBytes - 1).clamp(offset, total - 1)
            : offset + chunkBytes - 1;
        TunnelResponse response;
        try {
          response = await tunnel.request(
            'GET',
            path,
            headers: <String, String>{
              'range': 'bytes=$offset-$requestEnd',
              ...extraHeaders,
            },
          ).timeout(_requestTimeout);
        } catch (_) {
          return null;
        }
        if (requireVariant != null && requireVariant.isNotEmpty) {
          final got = (response.headers['x-stream-variant'] ?? '').trim();
          if (got != requireVariant) {
            // 对端未提供目标变体（如回退成原文件）：放弃缓存，
            // 避免把原文件误存为省流变体。
            response.cancel();
            return null;
          }
        }
        if (disallowVariant != null && disallowVariant.isNotEmpty) {
          final got = (response.headers['x-stream-variant'] ?? '').trim();
          if (got == disallowVariant) {
            response.cancel();
            return null;
          }
        }
        if (ext.isEmpty) {
          ext = _extFromContentType(response.headers['content-type']);
        }

        if (response.status == HttpStatus.partialContent) {
          final cr = _parseContentRange(response.headers['content-range']);
          if (cr == null ||
              cr.start != offset ||
              cr.end < cr.start ||
              cr.total <= 0 ||
              cr.total > _limitBytes) {
            response.cancel();
            return null;
          }
          total = cr.total;
          final expected = cr.end - cr.start + 1;
          final chunkWritten =
              await _pumpChunk(response, sink, written, epoch, isCancelled);
          if (chunkWritten != expected) return null;
          written += chunkWritten;
          offset += chunkWritten;
        } else if (offset == 0 && response.status == HttpStatus.ok) {
          // 对端不支持 Range：退回整首流式下载，仍按总长度校验完整性。
          final contentLength =
              int.tryParse((response.headers['content-length'] ?? '').trim());
          if (contentLength != null && contentLength > 0) total = contentLength;
          if (total <= 0 || total > _limitBytes) {
            response.cancel();
            return null;
          }
          final chunkWritten =
              await _pumpChunk(response, sink, written, epoch, isCancelled);
          written += chunkWritten;
          break;
        } else {
          response.cancel();
          return null;
        }

        if (offset >= total) break;
        if (canceled()) return null;
        // 播放中在分片之间让出隧道带宽，避免缓存下载抢占正在播放的音频流。
        if (_playbackActive) {
          await Future<void>.delayed(
            isPrefetch ? _prefetchChunkDelay : _downloadChunkDelay,
          );
        }
      }
    } catch (_) {
      return null;
    } finally {
      if (sink != null) {
        try {
          await sink.flush();
        } catch (_) {}
        try {
          await sink.close();
        } catch (_) {}
      }
    }
    if (canceled()) return null;
    if (written <= 0 || written != total) return null;
    return _DownloadOutcome(written: written, total: total, ext: ext);
  }

  Future<int> _pumpChunk(
    TunnelResponse response,
    IOSink sink,
    int alreadyWritten,
    int epoch,
    bool Function()? isCancelled,
  ) async {
    var chunkWritten = 0;
    final body = response.body.timeout(
      _chunkIdleTimeout,
      onTimeout: (events) {
        events
          ..addError(TimeoutException('audio cache stream stalled'))
          ..close();
      },
    );
    await for (final chunk in body) {
      if (epoch != _epoch ||
          _disposed ||
          (isCancelled?.call() ?? false)) {
        response.cancel();
        throw StateError('audio cache download canceled');
      }
      chunkWritten += chunk.length;
      if (alreadyWritten + chunkWritten > _limitBytes) {
        response.cancel();
        throw StateError('audio cache download exceeds limit');
      }
      sink.add(chunk);
    }
    return chunkWritten;
  }

  static _ContentRange? _parseContentRange(String? header) {
    if (header == null) return null;
    final value = header.trim();
    if (!value.toLowerCase().startsWith('bytes ')) return null;
    final rest = value.substring(6).trim();
    final slash = rest.indexOf('/');
    if (slash <= 0) return null;
    final range = rest.substring(0, slash).trim();
    final total = int.tryParse(rest.substring(slash + 1).trim());
    final dash = range.indexOf('-');
    if (dash <= 0 || total == null) return null;
    final start = int.tryParse(range.substring(0, dash).trim());
    final end = int.tryParse(range.substring(dash + 1).trim());
    if (start == null || end == null) return null;
    return _ContentRange(start, end, total);
  }

  Future<void> _deleteIfExists(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // 容量管理与淘汰
  // ---------------------------------------------------------------------------

  @override
  Future<void> setLimitBytes(int bytes) async {
    await _readyCompleter.future;
    var clamped = bytes;
    if (clamped < _minLimitBytes) clamped = _minLimitBytes;
    _limitBytes = clamped;
    try {
      await _prefs?.setInt(_limitPrefsKey, clamped);
    } catch (_) {}
    if (_supported) await _enforceInternal();
    _notify();
  }

  @override
  Future<int> enforceLimit() async {
    await _readyCompleter.future;
    return _enforceInternal();
  }

  /// 构造淘汰保护集合：正在播放曲目的所有变体 + 当前下载条目 + 下一首预取窗口。
  Set<String> _protectKeys({String? protectEntryKey}) {
    final protect = <String>{};
    final nowPlaying = _nowPlayingId;
    if (nowPlaying != null && nowPlaying.isNotEmpty) {
      for (final key in _entries.keys) {
        if (cacheTrackIdOf(key) == nowPlaying) protect.add(key);
      }
    }
    protect.addAll(_prefetchDesired);
    if (protectEntryKey != null && protectEntryKey.isNotEmpty) {
      protect.add(protectEntryKey);
    }
    return protect;
  }

  /// 依次执行：低码率 TTL 清理（仅同曲已有高码率时）→ 低码率独立配额
  /// → 总配额淘汰。
  Future<int> _enforceInternal() async {
    if (!_supported) return 0;
    var removed = 0;

    // 1) 同曲已有高码率且低码率 7 天未命中：清理可重建的低码率副本。
    final ttlKeys = computeLowTtlCleanup(
      _entries,
      nowMs: _nowMs(),
      protect: _protectKeys(),
    );
    for (final key in ttlKeys) {
      final entry = _entries[key];
      if (entry == null) continue;
      await _deleteEntry(key, entry);
      removed++;
      debugPrint('audio cache evicted low ttl $key size=${entry.size}');
    }

    // 2) 低码率独立配额：只淘汰低码率变体，不因低码率超限删高码率。
    final lowLimit = _lowLimitBytes();
    var lowUsed = 0;
    for (final e in _entries.entries) {
      if (isLowVariant(e.value.variant)) lowUsed += e.value.size;
    }
    if (lowUsed > lowLimit) {
      final order =
          computeLowEvictionOrder(_entries, _stats, protect: _protectKeys());
      for (final key in order) {
        if (lowUsed <= lowLimit) break;
        final entry = _entries[key];
        if (entry == null) continue;
        await _deleteEntry(key, entry);
        lowUsed -= entry.size;
        removed++;
        debugPrint('audio cache evicted low quota $key size=${entry.size}');
      }
    }

    // 3) 总配额：高码率先于低码率淘汰，保护当前播放与预取窗口。
    if (_usedBytes > _limitBytes) {
      final order = computeEvictionOrder(_entries, _stats, protect: _protectKeys());
      for (final id in order) {
        if (_usedBytes <= _limitBytes) break;
        final entry = _entries[id];
        if (entry == null) continue;
        await _deleteEntry(id, entry);
        removed++;
        final stat = _stats[cacheTrackIdOf(id)];
        debugPrint('audio cache evicted $id '
            '(plays=${stat?.playCount ?? 0} '
            'last=${stat?.lastPlayedAt ?? 0} size=${entry.size})');
      }
    }
    if (removed > 0) {
      await _save();
      _notify();
    }
    return removed;
  }

  /// 缓存新歌前腾空间：按同一淘汰规则删到「已用 + 新增 <= 上限」。
  Future<void> _makeRoomFor(int incomingSize, {String? protectKey}) async {
    if (incomingSize <= 0) return;
    if (_usedBytes + incomingSize <= _limitBytes) return;
    final protect = _protectKeys(protectEntryKey: protectKey);
    final order = computeEvictionOrder(_entries, _stats, protect: protect);
    var removed = 0;
    for (final id in order) {
      if (_usedBytes + incomingSize <= _limitBytes) break;
      final entry = _entries[id];
      if (entry == null) continue;
      await _deleteEntry(id, entry);
      removed++;
    }
    if (removed > 0) {
      await _save();
      _notify();
    }
  }

  Future<void> _deleteEntry(String id, CacheEntryInfo entry) async {
    _entries.remove(id);
    _usedBytes -= entry.size;
    if (_usedBytes < 0) _usedBytes = 0;
    final filesDir = _filesDir;
    if (filesDir == null) return;
    final path = '${filesDir.path}/${entry.file}';
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
      unawaited(scanMediaFiles([path]));
    } catch (e) {
      debugPrint('audio cache delete file failed ${entry.file}: $e');
    }
  }

  @override
  Future<void> clear() async {
    await _readyCompleter.future;
    if (!_supported) return;
    _epoch++;
    _prefetchGeneration++;
    _clearQueueMaps();
    final filesDir = _filesDir;
    if (filesDir != null) {
      final cachedFiles = <String>{
        for (final entry in _entries.values) entry.file,
      };
      final removedPaths = <String>[];
      try {
        await for (final entity in filesDir.list()) {
          if (entity is! File) continue;
          final segments = entity.uri.pathSegments;
          final name = segments.isEmpty ? '' : segments.last;
          // 只清理缓存索引引用的文件与 .part 临时文件，保留未知普通文件。
          if (!cachedFiles.contains(name) && !name.endsWith('.part')) continue;
          try {
            await entity.delete();
            if (!name.endsWith('.part')) removedPaths.add(entity.path);
          } catch (_) {}
        }
      } catch (_) {}
      if (removedPaths.isNotEmpty) unawaited(scanMediaFiles(removedPaths));
    }
    _entries.clear();
    _usedBytes = 0;
    await _save();
    _notify();
  }

  // ---------------------------------------------------------------------------
  // 缓存命中：直接以本地文件响应 Range 请求
  // ---------------------------------------------------------------------------

  @override
  bool hasVariant(String trackId, String variant) =>
      _entries.containsKey(cacheEntryKey(trackId, variant));

  @override
  List<String> availableVariants(String trackId) {
    final out = <String>[];
    for (final entry in _entries.entries) {
      if (cacheTrackIdOf(entry.key) == trackId) out.add(entry.value.variant);
    }
    return out;
  }

  @override
  String? cachedPath(String trackId, {String variant = cacheVariantOrig}) {
    final entry = _entries[cacheEntryKey(trackId, variant)];
    final filesDir = _filesDir;
    if (entry == null || filesDir == null) return null;
    return '${filesDir.path}/${entry.file}';
  }

  /// 若 [trackId] 的原文件有完整缓存则直接写响应并返回 true；未命中返回 false。
  ///
  /// 所有可能在写响应头之前失败的步骤都会返回 false，交由上层走隧道；
  /// 一旦开始写响应，异常都在内部消化并返回 true。
  Future<bool> tryServe(HttpRequest request, String trackId) =>
      tryServeVariant(request, trackId, cacheVariantOrig);

  /// 若 [trackId] 的 [variant] 变体有完整缓存则直接响应并返回 true。
  Future<bool> tryServeVariant(
    HttpRequest request,
    String trackId,
    String variant,
  ) async {
    // 缓存索引尚在异步初始化时最多等一小段时间，避免请求无限挂起拖死播放器。
    if (!_readyCompleter.isCompleted) {
      try {
        await _readyCompleter.future.timeout(const Duration(seconds: 10));
      } catch (_) {
        return false;
      }
    }
    if (!_supported) return false;
    final entry = _entries[cacheEntryKey(trackId, variant)];
    if (entry == null) return false;
    final filesDir = _filesDir;
    if (filesDir == null) return false;
    final file = File('${filesDir.path}/${entry.file}');
    int total;
    try {
      if (!await file.exists()) return false;
      total = await file.length();
    } catch (_) {
      return false;
    }
    if (total <= 0) return false;
    // 命中即刷新 last_used_at（节流 1 小时），供低码率 TTL 清理使用。
    final now = _nowMs();
    if (now - entry.lastUsedTimestamp >= _touchIntervalMs) {
      _entries[cacheEntryKey(trackId, variant)] =
          entry.copyWith(lastUsedAt: now);
      _scheduleSave();
    }
    try {
      await _serveFileRange(
        request,
        file,
        total,
        entry.ext,
        variant: entry.variant,
      );
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
    return true;
  }

  Future<void> _serveFileRange(
    HttpRequest request,
    File file,
    int total,
    String ext, {
    String variant = cacheVariantOrig,
  }) async {
    final response = request.response;
    response.headers.set('content-type', _contentType(ext));
    response.headers.set('accept-ranges', 'bytes');
    response.headers.set('cache-control', 'private, max-age=3600');
    response.headers.set(
      'x-stream-variant',
      variant == cacheVariantLow128 ? 'low' : 'orig',
    );

    var start = 0;
    var end = total - 1;
    var partial = false;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    if (rangeHeader != null && rangeHeader.trim().isNotEmpty) {
      final spec = _parseRange(rangeHeader, total);
      if (spec == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set('content-range', 'bytes */$total');
        await response.close();
        return;
      }
      if (spec.partial) {
        start = spec.start;
        end = spec.end;
        partial = true;
      }
    }
    final length = end - start + 1;
    if (partial) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set('content-range', 'bytes $start-$end/$total');
    } else {
      response.statusCode = HttpStatus.ok;
    }
    response.contentLength = length;
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    await response.addStream(file.openRead(start, end + 1));
    await response.close();
  }

  _RangeSpec? _parseRange(String header, int total) {
    final value = header.trim();
    if (!value.toLowerCase().startsWith('bytes=')) {
      // 不认识的单位按 RFC 忽略 Range，返回完整内容
      return _RangeSpec(0, total - 1, false);
    }
    final first = value.substring(6).split(',').first.trim();
    final dash = first.indexOf('-');
    if (dash < 0) return null;
    final startPart = first.substring(0, dash).trim();
    final endPart = first.substring(dash + 1).trim();
    if (startPart.isEmpty) {
      // 后缀范围：bytes=-N
      final suffix = int.tryParse(endPart);
      if (suffix == null || suffix <= 0) return null;
      final start = suffix >= total ? 0 : total - suffix;
      return _RangeSpec(start, total - 1, true);
    }
    final start = int.tryParse(startPart);
    if (start == null || start < 0 || start >= total) return null;
    var end = total - 1;
    if (endPart.isNotEmpty) {
      final parsedEnd = int.tryParse(endPart);
      if (parsedEnd == null) return null;
      end = parsedEnd >= total ? total - 1 : parsedEnd;
      if (end < start) return null;
    }
    return _RangeSpec(start, end, true);
  }

  static String _contentType(String ext) {
    switch (ext.trim().toLowerCase().replaceFirst('.', '')) {
      case 'mp3':
        return 'audio/mpeg';
      case 'flac':
        return 'audio/flac';
      case 'wav':
        return 'audio/wav';
      case 'aac':
        return 'audio/aac';
      case 'm4a':
        return 'audio/mp4';
      case 'ogg':
        return 'audio/ogg';
      default:
        return 'application/octet-stream';
    }
  }

  /// 根据响应头 content-type 推导转码产物的文件扩展名。
  static String _extFromContentType(String? header) {
    final value = (header ?? '').split(';').first.trim().toLowerCase();
    switch (value) {
      case 'audio/mpeg':
      case 'audio/mp3':
        return 'mp3';
      case 'audio/aac':
      case 'audio/aacp':
        return 'aac';
      case 'audio/mp4':
      case 'audio/x-m4a':
      case 'audio/m4a':
        return 'm4a';
      case 'audio/ogg':
      case 'application/ogg':
        return 'ogg';
      case 'audio/flac':
      case 'audio/x-flac':
        return 'flac';
      case 'audio/wav':
      case 'audio/x-wav':
      case 'audio/wave':
        return 'wav';
      case 'audio/opus':
        return 'opus';
      default:
        return '';
    }
  }

  static String _safeId(String id) =>
      id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

  static String _safeExt(String ext) {
    final cleaned =
        ext.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    return cleaned.isEmpty ? 'audio' : cleaned;
  }

  static String _truncateBytes(String text, int maxBytes) {
    if (utf8.encode(text).length <= maxBytes) return text;
    final buf = StringBuffer();
    var bytes = 0;
    for (final rune in text.runes) {
      final s = String.fromCharCode(rune);
      final len = utf8.encode(s).length;
      if (bytes + len > maxBytes) break;
      buf.write(s);
      bytes += len;
    }
    return buf.toString().trim();
  }

  static String _sanitizeName(String input) {
    var text = input
        .replaceAll(RegExp(r'[\x00-\x1f\x7f/\\:*?"<>|]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final runes = text.runes;
    if (runes.length > 60) {
      text = String.fromCharCodes(runes.take(60)).trim();
    }
    return _truncateBytes(text, 180);
  }

  /// 缓存文件基础名：`歌手 - 歌名`（缺少歌手或歌名时取另一项）。
  static String _friendlyBase(String artist, String title) {
    final a = _sanitizeName(artist);
    final t = _sanitizeName(title);
    String combined;
    if (a.isNotEmpty && t.isNotEmpty) {
      combined = '$a - $t';
    } else if (t.isNotEmpty) {
      combined = t;
    } else if (a.isNotEmpty) {
      combined = a;
    } else {
      return '';
    }
    return _truncateBytes(combined, 180).trim();
  }

  Set<String> _takenFileNames(String entryKey) => {
        for (final e in _entries.entries)
          if (e.key != entryKey) e.value.file,
      };

  /// 选择不与其他缓存冲突的文件名；元数据为空时回退到
  /// `<trackId>.<ext>`（low 变体为 `<trackId>-low.<ext>`）。
  Future<String> _pickFileName(
    Directory filesDir,
    String entryKey,
    String artist,
    String title,
    String ext, {
    String? ownFile,
    String variant = cacheVariantOrig,
  }) async {
    final suffix = _safeExt(ext);
    final base = _friendlyBase(artist, title);
    final safeId = _safeId(cacheTrackIdOf(entryKey));
    final isLow = variant != cacheVariantOrig && variant.isNotEmpty;
    final variantTag = variant == cacheVariantLow128 ? '128K' : variant;
    final displayBase =
        isLow && base.isNotEmpty ? '$base ($variantTag)' : base;
    final fallbackBase = isLow ? '$safeId-low' : safeId;
    if (displayBase.isEmpty) {
      final fallback = '$fallbackBase.$suffix';
      if (fallback == ownFile) return fallback;
      final taken = _takenFileNames(entryKey);
      if (!taken.contains(fallback) &&
          !await File('${filesDir.path}/$fallback').exists()) {
        return fallback;
      }
      return _dedupeName(
        filesDir,
        fallbackBase,
        suffix,
        entryKey,
        ownFile: ownFile,
        fallbackBase: fallbackBase,
      );
    }
    final candidate = '$displayBase.$suffix';
    if (candidate == ownFile) return candidate;
    final taken = _takenFileNames(entryKey);
    if (!taken.contains(candidate) &&
        !await File('${filesDir.path}/$candidate').exists()) {
      return candidate;
    }
    return _dedupeName(
      filesDir,
      displayBase,
      suffix,
      entryKey,
      ownFile: ownFile,
      fallbackBase: fallbackBase,
    );
  }

  Future<String> _dedupeName(
    Directory filesDir,
    String base,
    String suffix,
    String entryKey, {
    String? ownFile,
    String? fallbackBase,
  }) async {
    final taken = _takenFileNames(entryKey);
    for (var i = 2; i <= 999; i++) {
      final candidate = '$base ($i).$suffix';
      if (candidate == ownFile) return candidate;
      if (taken.contains(candidate)) continue;
      if (!await File('${filesDir.path}/$candidate').exists()) return candidate;
    }
    return '${fallbackBase ?? _safeId(cacheTrackIdOf(entryKey))}.$suffix';
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _prefetchGeneration++;
    _clearQueueMaps();
    final timer = _saveTimer;
    _saveTimer = null;
    if (timer != null && timer.isActive) {
      timer.cancel();
      unawaited(_save());
    }
    super.dispose();
  }
}

class _DownloadOutcome {
  const _DownloadOutcome({
    required this.written,
    required this.total,
    required this.ext,
  });

  final int written;
  final int total;
  final String ext;
}

class _RangeSpec {
  const _RangeSpec(this.start, this.end, this.partial);

  final int start;
  final int end;
  final bool partial;
}

class _ContentRange {
  const _ContentRange(this.start, this.end, this.total);

  final int start;
  final int end;
  final int total;
}

class _StorageInfo {
  const _StorageInfo({this.publicPath = '', this.granted = false});

  final String publicPath;
  final bool granted;
}
