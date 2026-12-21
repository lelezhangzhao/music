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
const int _indexVersion = 2;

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
  })  : _injectedDir = directory,
        _injectedLimit = initialLimitBytes;

  /// 仅测试注入用：指定缓存根目录 / 初始上限。
  final Directory? _injectedDir;
  final int? _injectedLimit;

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
  final Completer<void> _readyCompleter = Completer<void>();

  int _limitBytes = defaultCacheLimitBytes;
  int _usedBytes = 0;
  int _epoch = 0;
  String? _nowPlayingId;
  bool _playbackActive = false;

  final Map<String, CacheEntryInfo> _entries = <String, CacheEntryInfo>{};
  final Map<String, TrackPlayStat> _stats = <String, TrackPlayStat>{};

  final LinkedHashMap<String, Track> _queue = LinkedHashMap<String, Track>();
  final Map<String, Future<TunnelClient?> Function()> _providers =
      <String, Future<TunnelClient?> Function()>{};
  final Map<String, String> _queueVariants = <String, String>{};
  final Map<String, String> _queueModes = <String, String>{};
  final Set<String> _scheduled = <String>{};
  bool _pumping = false;
  Future<void> _saveChain = Future<void>.value();
  Timer? _saveTimer;

  @override
  bool get isSupported => _supported;

  @override
  CacheStats get stats => CacheStats(
        usedBytes: _usedBytes,
        limitBytes: _limitBytes,
        entryCount: _entries.length,
        supported: _supported,
        rootPath: _rootDir?.path ?? '',
        external: _external,
        needsPermission: _needsPermission,
      );

  /// 初始化：读取索引、校正文件、执行一次超限清理。
  @override
  Future<void> ensureInitialized() async {
    if (_readyCompleter.isCompleted) return;
    if (_initializing) {
      await _readyCompleter.future;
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
      _queue.clear();
      _providers.clear();
      _queueVariants.clear();
      _queueModes.clear();
      _scheduled.clear();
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
    final indexFile = _indexFile;
    if (indexFile == null) return;
    try {
      if (!await indexFile.exists()) return;
      final raw = await indexFile.readAsString();
      if (raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final entriesRaw = decoded['entries'];
      if (entriesRaw is Map) {
        entriesRaw.forEach((key, value) {
          if (value is Map) {
            try {
              _entries[key.toString()] =
                  CacheEntryInfo.fromJson(value.cast<String, dynamic>());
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
    var changed = false;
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
              );
              _entries[id] = entry;
              changed = true;
            } catch (_) {}
          }
        }
        final current = File('${filesDir.path}/${entry.file}');
        final len = await current.length();
        if (len != entry.size) {
          _entries[id] = CacheEntryInfo(
            file: entry.file,
            size: len,
            ext: entry.ext,
            createdAt: entry.createdAt,
            title: entry.title,
            artist: entry.artist,
            variant: entry.variant,
          );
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
    _playbackActive = active;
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
      stat.lastPlayedAt = DateTime.now().millisecondsSinceEpoch;
      _trimStats();
      _scheduleSave();
      _enqueue(track, tunnelProvider, policy);
    }());
  }

  void _enqueue(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider,
    StreamPolicy? policy,
  ) {
    final needsLow = StreamPolicy.trackNeedsLow(track);
    final preferLow = needsLow &&
        policy != null &&
        (policy.forceLow || (policy.relay && policy.relayLowBitrate));
    if (preferLow) {
      // Agent 尚不支持转码时不在中继下继续回填原文件，避免占满上行带宽。
      if (!policy.transcodeSupported) return;
      _enqueueVariant(
        track,
        tunnelProvider,
        variant: cacheVariantLow128,
        mode: policy.relay ? 'relay' : '',
      );
      return;
    }
    _enqueueVariant(
      track,
      tunnelProvider,
      variant: cacheVariantOrig,
      mode: (policy?.relay ?? false) ? 'relay' : '',
    );
  }

  void _enqueueVariant(
    Track track,
    Future<TunnelClient?> Function() tunnelProvider, {
    required String variant,
    required String mode,
  }) {
    final entryKey = cacheEntryKey(track.id, variant);
    if (_entries.containsKey(entryKey)) return;
    if (_scheduled.contains(entryKey)) return;
    _scheduled.add(entryKey);
    _queue[entryKey] = track;
    _providers[entryKey] = tunnelProvider;
    _queueVariants[entryKey] = variant;
    _queueModes[entryKey] = mode;
    unawaited(_pump());
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (_queue.isNotEmpty) {
        final key = _queue.keys.first;
        final track = _queue.remove(key)!;
        final provider = _providers.remove(key);
        final variant = _queueVariants.remove(key) ?? cacheVariantOrig;
        final mode = _queueModes.remove(key) ?? '';
        try {
          if (provider != null) {
            await _downloadVariant(track, key, variant, mode, provider);
          }
        } catch (e) {
          debugPrint('audio cache download failed ${track.id}: $e');
        } finally {
          _scheduled.remove(key);
        }
      }
    } finally {
      _pumping = false;
    }
  }

  Future<void> _downloadVariant(
    Track track,
    String entryKey,
    String variant,
    String mode,
    Future<TunnelClient?> Function() tunnelProvider,
  ) async {
    if (!_supported) return;
    if (_entries.containsKey(entryKey)) return;
    final isLow = variant == cacheVariantLow128;
    if (!isLow && track.size > _limitBytes) return;
    final filesDir = _filesDir;
    if (filesDir == null) return;
    final epoch = _epoch;

    // 按元数据大小预估并预先腾出空间（low 变体大小未知，转正后再按实际大小清理）
    if (!isLow && track.size > 0) {
      await _makeRoomFor(track.size, protectKey: entryKey);
    }

    TunnelClient? tunnel;
    try {
      tunnel = await tunnelProvider().timeout(_tunnelTimeout);
    } catch (_) {
      tunnel = null;
    }
    if (tunnel == null || tunnel.isClosed) return;

    final safeId = _safeId(track.id);
    final tmp = File('${filesDir.path}/${isLow ? '$safeId.low' : safeId}.part');
    final extraHeaders = isLow
        ? <String, String>{
            'x-stream-quality': 'low',
            if (mode.isNotEmpty) 'x-stream-mode': mode,
            'priority': 'background',
            'flow-window': '65536',
          }
        : <String, String>{
            if (mode.isNotEmpty) 'x-stream-mode': mode,
          };
    final outcome = await _downloadToTemp(
      tunnel: tunnel,
      path: '/stream/${Uri.encodeComponent(track.id)}',
      tmp: tmp,
      metadataSize: isLow ? 0 : track.size,
      epoch: epoch,
      extraHeaders: extraHeaders,
      requireVariant: isLow ? 'low' : null,
    );
    if (outcome == null || epoch != _epoch) {
      await _deleteIfExists(tmp);
      return;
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
      if (epoch != _epoch) {
        // 下载期间发生了 clear()/目录切换：不要留下孤儿文件与索引项。
        await _deleteIfExists(dest);
        return;
      }

      final old = _entries.remove(entryKey);
      if (old != null) _usedBytes -= old.size;
      _entries[entryKey] = CacheEntryInfo(
        file: fileName,
        size: outcome.written,
        ext: ext,
        createdAt: DateTime.now().millisecondsSinceEpoch,
        title: track.title,
        artist: track.artist,
        variant: variant,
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
  }) async {
    var total = metadataSize > 0 ? metadataSize : 0;
    if (total > _limitBytes) return null;
    IOSink? sink;
    var written = 0;
    var offset = 0;
    var ext = '';
    try {
      sink = tmp.openWrite();
      while (true) {
        if (epoch != _epoch || _disposed) return null;
        final requestEnd = total > 0
            ? (offset + _downloadChunkBytes - 1).clamp(offset, total - 1)
            : offset + _downloadChunkBytes - 1;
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
          final chunkWritten = await _pumpChunk(response, sink, written, epoch);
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
          final chunkWritten = await _pumpChunk(response, sink, written, epoch);
          written += chunkWritten;
          break;
        } else {
          response.cancel();
          return null;
        }

        if (offset >= total) break;
        // 播放中在分片之间让出隧道带宽，避免缓存下载抢占正在播放的音频流。
        if (_playbackActive) {
          await Future<void>.delayed(_downloadChunkDelay);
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
    if (epoch != _epoch || _disposed) return null;
    if (written <= 0 || written != total) return null;
    return _DownloadOutcome(written: written, total: total, ext: ext);
  }

  Future<int> _pumpChunk(
    TunnelResponse response,
    IOSink sink,
    int alreadyWritten,
    int epoch,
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
      if (epoch != _epoch || _disposed) {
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

  /// 构造淘汰保护集合：正在播放曲目的所有变体 + 当前正在下载的条目。
  Set<String> _protectKeys({String? protectEntryKey}) {
    final protect = <String>{};
    final nowPlaying = _nowPlayingId;
    if (nowPlaying != null && nowPlaying.isNotEmpty) {
      for (final key in _entries.keys) {
        if (cacheTrackIdOf(key) == nowPlaying) protect.add(key);
      }
    }
    if (protectEntryKey != null && protectEntryKey.isNotEmpty) {
      protect.add(protectEntryKey);
    }
    return protect;
  }

  Future<int> _enforceInternal() async {
    if (!_supported || _usedBytes <= _limitBytes) return 0;
    final protect = _protectKeys();
    final order = computeEvictionOrder(_entries, _stats, protect: protect);
    var removed = 0;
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
    _queue.clear();
    _providers.clear();
    _queueVariants.clear();
    _queueModes.clear();
    _scheduled.clear();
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
