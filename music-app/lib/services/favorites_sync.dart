import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'api_client.dart';

// 曲库重命名后的收藏 ID 对账逻辑（favoriteSearchTerms / matchMovedFavorite /
// reconcileFavorites 等）位于 favorites_reconcile.dart，在此统一导出，
// 调用方只需 import favorites_sync.dart。
export 'favorites_reconcile.dart';

/// 我的收藏同步控制器：
/// - SharedPreferences 仅作为本地缓存，登录后与服务端双向同步；
/// - 首次升级把本地已有收藏迁移到服务端；
/// - 离线操作记录为待同步队列并自动重试，服务端返回后以服务端列表为准，
///   再叠加尚未同步完成的本地待办，避免离线修改被旧的服务端数据覆盖。
class FavoritesSyncController {
  FavoritesSyncController({
    SharedPreferences? prefs,
    required this.baseUrl,
    required this.user,
    required Map<String, Track> favorites,
    required this.remote,
    required VoidCallback onChanged,
    this.retryDelay = const Duration(seconds: 20),
    this.migrateLegacy,
  })  : _prefs = prefs,
        _favorites = favorites,
        _onChanged = onChanged;

  final SharedPreferences? _prefs;
  final String baseUrl;
  final String user;
  final Map<String, Track> _favorites;
  final FavoritesRemote remote;
  final VoidCallback _onChanged;
  final Duration retryDelay;

  /// 首次升级迁移前的对账钩子：把本地旧收藏（可能含已失效的旧曲目 ID）
  /// 映射为当前曲库的新 ID。返回 null 表示保留原样；抛错时中止本次同步并
  /// 等待重试，避免本地旧收藏被服务端列表覆盖丢失。
  final Future<Map<String, Track>?> Function(Map<String, Track> local)?
      migrateLegacy;

  final Map<String, bool> _pending = <String, bool>{};
  Future<void>? _running;
  Timer? _retryTimer;
  bool _rerunRequested = false;
  bool _disposed = false;
  int _retryAttempt = 0;

  String get _favoritesKey => 'favorites::$baseUrl::$user';
  String get _pendingKey => 'favorites_pending::$baseUrl::$user';
  String get _migratedKey => 'favorites_server_v1::$baseUrl::$user';

  /// 读取本地缓存与待同步队列；不自动发起请求，由调用方先完成本地对账
  /// （曲库重命名会改变曲目 ID），再调用 [syncNow] 与服务端双向同步。
  Future<void> start() async {
    if (_disposed) return;
    _loadLocalFavorites();
    _loadPending();
  }

  /// 切换收藏：先更新本地并持久化，再异步同步到服务端；离线时保留待办自动重试。
  Future<void> toggle(Track track) async {
    if (_disposed || track.id.isEmpty) return;
    if (_favorites.containsKey(track.id)) {
      _favorites.remove(track.id);
    } else {
      _favorites[track.id] = track;
    }
    final favorite = _favorites.containsKey(track.id);
    _pending[track.id] = favorite;
    await _persistFavorites();
    await _persistPending();
    if (_disposed) return;
    _notify();
    unawaited(syncNow());
  }

  /// 应用本地收藏对账结果（旧 ID 映射为新 ID、元数据刷新、失效曲目移除）：
  /// 把差异写入待同步队列（旧 ID 删除、新 ID 添加）并提交到服务端。
  Future<void> applyReconciled(Map<String, Track> next) async {
    if (_disposed) return;
    _enqueueReconcileDiff(Map<String, Track>.of(_favorites), next);
    _favorites
      ..clear()
      ..addAll(next);
    await _persistFavorites();
    await _persistPending();
    if (_disposed) return;
    _notify();
    unawaited(syncNow());
  }

  /// 立即同步待办并拉取服务端收藏；并发调用会复用同一轮并在结束后补跑一轮。
  Future<void> syncNow() {
    if (_disposed) return Future.value();
    _retryTimer?.cancel();
    _retryTimer = null;
    final running = _running;
    if (running != null) {
      _rerunRequested = true;
      return running;
    }
    late final Future<void> future;
    future = _runLoop().whenComplete(() {
      if (!identical(_running, future)) return;
      _running = null;
      // 覆盖「本轮刚结束、结果尚未清理时又被触发」的窗口，避免漏同步。
      if (_rerunRequested && !_disposed) {
        _rerunRequested = false;
        unawaited(syncNow());
      }
    });
    _running = future;
    return future;
  }

  Future<void> _runLoop() async {
    while (!_disposed) {
      _rerunRequested = false;
      final ok = await _syncOnce();
      if (!ok || !_rerunRequested) return;
    }
  }

  /// 返回 true 表示本轮成功完成；false 表示已失败安排重试或控制器已销毁。
  Future<bool> _syncOnce() async {
    try {
      if (!await _ensureMigrated()) return false;
      await _flushPending();
      if (_disposed) return false;
      final serverTracks = await remote.fetchFavorites();
      if (_disposed) return false;
      _applyServer(serverTracks);
      await _persistFavorites();
      if (_disposed) return false;
      _retryAttempt = 0;
      _notify();
      return true;
    } catch (e) {
      if (_disposed) return false;
      debugPrint('[favorites] sync failed: $e');
      if (!_shouldRetry(e)) return false;
      _scheduleRetry();
      return false;
    }
  }

  /// 首次升级：把当前本地收藏（已完成对账映射）全部排入待上传队列。
  /// 网络异常会向上抛出交由重试逻辑处理，此时不写入迁移标记，
  /// 下次同步重试，避免旧收藏被服务端列表覆盖丢失。
  Future<bool> _ensureMigrated() async {
    if (_prefs?.getBool(_migratedKey) == true) return true;
    final migrate = migrateLegacy;
    if (migrate != null && _favorites.isNotEmpty) {
      final before = Map<String, Track>.of(_favorites);
      final migrated = await migrate(before);
      if (_disposed) return false;
      if (migrated != null) {
        _enqueueReconcileDiff(before, migrated);
        _favorites
          ..clear()
          ..addAll(migrated);
        await _persistFavorites();
        await _persistPending();
        _notify();
      }
    }
    if (_disposed) return false;
    // 老版本只有本地收藏：把当前本地列表全部排入待上传队列（幂等合并到服务端）。
    for (final id in _favorites.keys) {
      _pending.putIfAbsent(id, () => true);
    }
    await _persistPending();
    await _prefs?.setBool(_migratedKey, true);
    return !_disposed;
  }

  /// 对账差异入队：被移除/替换掉的旧 ID 标记为取消收藏，新映射出的 ID 标记为收藏。
  void _enqueueReconcileDiff(
    Map<String, Track> before,
    Map<String, Track> after,
  ) {
    for (final id in before.keys) {
      if (!after.containsKey(id)) _pending[id] = false;
    }
    for (final id in after.keys) {
      if (!before.containsKey(id)) _pending[id] = true;
    }
  }

  Future<void> _flushPending() async {
    while (!_disposed && _pending.isNotEmpty) {
      final entry = _pending.entries.first;
      await remote.setFavorite(
        trackId: entry.key,
        favorite: entry.value,
        track: entry.value ? _favorites[entry.key] : null,
      );
      if (_disposed) return;
      // 请求期间若用户再次切换同一曲目，以最新待办为准，不误删新状态。
      if (_pending[entry.key] == entry.value) {
        _pending.remove(entry.key);
        await _persistPending();
      }
    }
  }

  void _applyServer(List<Track> serverTracks) {
    final merged = <String, Track>{};
    for (final track in serverTracks) {
      if (track.id.isNotEmpty) merged[track.id] = track;
    }
    for (final entry in _pending.entries) {
      if (entry.value) {
        final local = _favorites[entry.key];
        if (local != null) merged[entry.key] = local;
      } else {
        merged.remove(entry.key);
      }
    }
    _favorites
      ..clear()
      ..addAll(merged);
  }

  bool _shouldRetry(Object error) {
    if (error is ApiException) {
      final status = error.status;
      if (status >= 400 && status < 500 && status != 408 && status != 429) {
        return false;
      }
    }
    return true;
  }

  void _scheduleRetry() {
    if (_disposed) return;
    _retryTimer?.cancel();
    final attempt = (_retryAttempt + 1).clamp(1, 4);
    _retryAttempt = attempt;
    _retryTimer = Timer(retryDelay * (1 << (attempt - 1)), () {
      _retryTimer = null;
      if (!_disposed) unawaited(syncNow());
    });
  }

  void _loadLocalFavorites() {
    _favorites.clear();
    final raw = _prefs?.getString(_favoritesKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is Map) {
            final track = Track.fromJson(item.cast<String, dynamic>());
            if (track.id.isNotEmpty) _favorites[track.id] = track;
          }
        }
      }
    } catch (_) {
      // 忽略损坏的本地收藏数据
    }
  }

  void _loadPending() {
    _pending.clear();
    final raw = _prefs?.getString(_pendingKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        decoded.forEach((key, value) {
          final id = key.toString().trim();
          if (id.isNotEmpty && value is bool) _pending[id] = value;
        });
      }
    } catch (_) {
      // 忽略损坏的待同步队列
    }
  }

  Future<void> _persistFavorites() async {
    try {
      await _prefs?.setString(
        _favoritesKey,
        jsonEncode(_favorites.values.map((t) => t.toJson()).toList()),
      );
    } catch (_) {}
  }

  Future<void> _persistPending() async {
    try {
      await _prefs?.setString(_pendingKey, jsonEncode(_pending));
    } catch (_) {}
  }

  void _notify() {
    if (!_disposed) _onChanged();
  }

  void dispose() {
    _disposed = true;
    _rerunRequested = false;
    _retryTimer?.cancel();
    _retryTimer = null;
    _running = null;
  }
}
