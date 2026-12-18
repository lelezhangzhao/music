import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cache/audio_cache.dart';
import '../lyrics/lyrics_repository.dart';
import '../models/models.dart';
import '../stream/stream_proxy.dart';
import 'api_client.dart';
import 'app_update_controller.dart';
import 'audio_route.dart';
import 'bluetooth_autoplay.dart';
import 'connection_manager.dart';
import 'lyrics_controller.dart';
import 'media/media_session.dart';
import 'play_queue.dart';
import 'player_controller.dart';
import 'playback_history.dart';
import 'poweramp_playlist.dart';
import 'poweramp_playlist_writer.dart';
import 'stream_keepalive.dart';

/// 应用级状态：登录会话、连接管理器、流代理、播放器与本地收藏。
class AppController extends ChangeNotifier {
  AppController({this.mediaSession});

  /// 系统媒体会话（Android 通知栏/锁屏播放控制），非 Android 为 null。
  final MediaSessionHandle? mediaSession;

  SharedPreferences? _prefs;
  bool _disposed = false;

  bool initializing = true;
  ApiClient? api;
  String? username;
  String? serverUrl;
  ConnectionManager? connection;
  StreamProxy? proxy;
  PlayerController? player;
  LyricsController? lyrics;
  LyricsRepository? lyricsRepository;
  AudioCache? audioCache;
  AppUpdateController? _update;
  int sessionKey = 0;

  /// 本地播放记录（设备级，登录/退出不重建）。
  PlaybackHistory? playbackHistory;

  AppUpdateController? get update => _update;

  Future<void>? _proxyReady;
  Future<PowerampPlaylistResult>? _powerampExport;
  BluetoothPlaybackCoordinator? _bluetoothCoordinator;
  int _powerampEpoch = 0;
  DateTime? _lastPowerampRefreshAttempt;

  /// 自动/手动刷新播放列表距今的节流窗口。
  static const Duration _powerampRefreshInterval = Duration(minutes: 5);

  bool get exportingPowerampPlaylist => _powerampExport != null;

  /// 最近一次导出/刷新播放列表的错误信息（成功后为 null）。
  String? powerampPlaylistError;

  /// 最近一次成功导出/刷新播放列表的时间（毫秒时间戳）。
  int? powerampPlaylistUpdatedAt;

  /// 是否启用「后台保活」前台服务（Poweramp 播放时需要，默认导出播放列表后开启）。
  bool powerampKeepAlive = false;

  /// 是否启用蓝牙耳机自动播放/断开自动暂停（默认开启）。
  bool bluetoothAutoPlay = true;

  final Map<String, Track> favorites = <String, Track>{};

  bool get loggedIn => api != null && connection != null && player != null;

  List<Track> get favoriteTracks => favorites.values.toList().reversed.toList();

  bool isFavorite(String trackId) => favorites.containsKey(trackId);

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    powerampKeepAlive = _prefs?.getBool('poweramp_keepalive') ??
        _prefs?.getBool('poweramp_playlist_enabled') ??
        false;
    bluetoothAutoPlay = _prefs?.getBool('bt_auto_play') ?? true;
    // 应用热更新控制器：设备级，登录/退出不重建
    _update ??= AppUpdateController(
      prefs: _prefs,
      baseUrlProvider: () =>
          api?.baseUrl ?? serverUrl ?? _prefs?.getString('server_url'),
    );
    unawaited(_update!.initialize());
    // 本地音频缓存与歌词二级缓存跨账号共享（设备级），只创建一次
    audioCache ??= createAudioCache();
    playbackHistory ??= PlaybackHistory(prefs: _prefs);
    final savedServer = _prefs?.getString('server_url');
    final savedToken = _prefs?.getString('token');
    final savedUser = _prefs?.getString('username');
    if (savedServer != null &&
        savedServer.isNotEmpty &&
        savedToken != null &&
        savedToken.isNotEmpty &&
        savedUser != null &&
        savedUser.isNotEmpty) {
      final client = ApiClient(savedServer)..token = savedToken;
      // 先用本地登录态立即进入首页，避免服务器不可达时 Splash 阻塞在 10s 超时上；
      // token 在后台异步校验，仅明确 401 时清会话。
      await _activate(client, savedUser);
      initializing = false;
      _notify();
      unawaited(_validateRestoredSession(client));
      return;
    }
    initializing = false;
    _notify();
  }

  /// 后台校验恢复的登录态：只有明确返回 401 才清理会话，网络异常保留本地登录。
  Future<void> _validateRestoredSession(ApiClient client) async {
    try {
      await client.agents();
    } on ApiException catch (e) {
      if (e.status != 401) return;
      if (_disposed || api != client) return; // 会话已切换/退出，忽略旧校验结果
      await _prefs?.remove('token');
      if (_disposed || api != client) return;
      powerampKeepAlive = false;
      await setStreamKeepAliveEnabled(false);
      await _disposeSession();
      _notify();
    } catch (_) {
      // 服务器暂时不可达时保留本地登录态，进入首页后自动重连
    }
  }

  Future<void> login({
    required String serverUrl,
    required String username,
    required String password,
  }) async {
    final client = ApiClient(serverUrl);
    try {
      final result = await client.login(username.trim(), password);
      client.token = result.token;
      await _prefs?.setString('server_url', client.baseUrl);
      await _prefs?.setString('token', result.token);
      await _prefs?.setString('username', username.trim());
      await _activate(client, username.trim());
    } catch (e) {
      client.close();
      rethrow;
    }
  }

  Future<void> logout() async {
    await _prefs?.remove('token');
    await setStreamKeepAliveEnabled(false);
    await _disposeSession();
    _notify();
  }

  Future<void> _activate(ApiClient client, String user) async {
    await _disposeSession();
    api = client;
    username = user;
    serverUrl = client.baseUrl;
    sessionKey++;
    _loadFavorites(client.baseUrl, user);

    final manager = ConnectionManager(api: client);
    final streamProxy = createStreamProxy(cache: audioCache);
    final proxyReady = streamProxy.start(manager.ensureTunnel);
    _proxyReady = proxyReady;
    unawaited(proxyReady.then((_) {}, onError: (Object _) {}));
    final initialMode = parsePlaybackMode(_prefs?.getString('playback_mode'));
    final playerController = PlayerController(
      connection: manager,
      proxy: streamProxy,
      proxyReady: proxyReady,
      cache: audioCache,
      history: playbackHistory,
      prefs: _prefs,
      snapshotKey: 'playback::${client.baseUrl}::$user',
      initialMode: initialMode,
    );
    final lyricsRepo = LyricsRepository(
      transport: TunnelLyricsTransport(manager.ensureTunnel),
    );
    final lyricsController = LyricsController(
      player: playerController,
      repository: lyricsRepo,
    );

    lyricsRepository = lyricsRepo;
    connection = manager;
    proxy = streamProxy;
    player = playerController;
    lyrics = lyricsController;
    mediaSession?.attach(playerController);
    final routeMonitor = createAudioRouteMonitor();
    final bluetoothCoordinator = BluetoothPlaybackCoordinator(
      monitor: routeMonitor,
      target: playerController,
      isEnabled: () => bluetoothAutoPlay,
    );
    _bluetoothCoordinator = bluetoothCoordinator;
    unawaited(bluetoothCoordinator.start());
    unawaited(manager.connect());
    // 流代理就绪后：恢复后台保活；先本地秒级改写已有播放列表端口，
    // 再静默刷新播放列表（流代理端口每次启动可能变化）。
    unawaited(proxyReady.then((_) async {
      if (api != client) return;
      await _syncPowerampKeepAlive();
      if (api != client) return;
      await patchPowerampPlaylistBaseIfNeeded();
      if (api != client) return;
      await refreshPowerampPlaylistIfEnabled();
    }, onError: (Object _) {}));
    _notify();
  }

  /// 等待流代理就绪（登录后调用）。
  Future<void> ensureProxyReady() async {
    try {
      await _proxyReady;
    } catch (_) {}
  }

  Future<bool> isPowerampPlaylistEnabled() async {
    final stored = _prefs?.getBool('poweramp_playlist_enabled');
    if (stored != null) return stored;
    // 兼容 pref 丢失/升级场景：磁盘上已有播放列表时视为已启用。
    final cache = audioCache;
    if (cache == null) return false;
    try {
      await cache.ensureInitialized();
      final stats = cache.stats;
      if (!stats.supported || !stats.external || stats.rootPath.isEmpty) {
        return false;
      }
      return await powerampPlaylistFileExists(rootPath: stats.rootPath);
    } catch (_) {
      return false;
    }
  }

  Future<void> _setPowerampPlaylistEnabled(bool value) async {
    try {
      await _prefs?.setBool('poweramp_playlist_enabled', value);
    } catch (_) {}
  }

  /// 手动开关「蓝牙耳机自动控制」（连接自动播放、断开自动暂停）。
  Future<void> setBluetoothAutoPlayEnabled(bool value) async {
    bluetoothAutoPlay = value;
    try {
      await _prefs?.setBool('bt_auto_play', value);
    } catch (_) {}
    _notify();
  }

  /// 手动开关「后台保活」（显示常驻通知，避免切到 Poweramp 后 App 被系统冻结）。
  Future<void> setPowerampKeepAliveEnabled(bool value) async {
    powerampKeepAlive = value;
    try {
      await _prefs?.setBool('poweramp_keepalive', value);
    } catch (_) {}
    await setStreamKeepAliveEnabled(value);
    _notify();
  }

  Future<void> _syncPowerampKeepAlive() async {
    final enabled = _prefs?.getBool('poweramp_keepalive') ??
        await isPowerampPlaylistEnabled();
    powerampKeepAlive = enabled;
    await setStreamKeepAliveEnabled(enabled);
    _notify();
  }

  /// 导出/更新供 Poweramp 扫描的全库播放列表（Music/yue/本地曲库.m3u8）。
  Future<PowerampPlaylistResult> exportPowerampPlaylist() {
    final running = _powerampExport;
    if (running != null) return running;
    final future = _runPowerampExport();
    _powerampExport = future;
    _notify();
    return future;
  }

  Future<PowerampPlaylistResult> _runPowerampExport() async {
    final epoch = _powerampEpoch;
    try {
      final result = await _exportPowerampPlaylistInternal();
      if (epoch == _powerampEpoch) {
        powerampPlaylistError = null;
        powerampPlaylistUpdatedAt = DateTime.now().millisecondsSinceEpoch;
      }
      return result;
    } catch (e) {
      if (epoch == _powerampEpoch) {
        powerampPlaylistError = e.toString();
      }
      rethrow;
    } finally {
      if (epoch == _powerampEpoch) {
        _powerampExport = null;
      }
      _notify();
    }
  }

  Future<PowerampPlaylistResult> _exportPowerampPlaylistInternal() async {
    final client = api;
    final streamProxy = proxy;
    final cache = audioCache;
    if (client == null || streamProxy == null) {
      throw const PowerampPlaylistException('尚未登录，无法导出播放列表');
    }
    if (cache == null) {
      throw const PowerampPlaylistException('当前平台不支持导出本地播放列表');
    }
    await ensureProxyReady();
    // 启动时缓存目录/索引仍在异步初始化，必须等就绪后再生成播放列表，
    // 否则自动刷新会静默失败导致播放列表端口停留在旧值。
    await cache.ensureInitialized();
    if (!cache.isSupported) {
      throw const PowerampPlaylistException('当前平台不支持导出本地播放列表');
    }
    final stats = cache.stats;
    if (!stats.supported || !stats.external || stats.rootPath.isEmpty) {
      throw const PowerampPlaylistException(
        '请先授予「所有文件访问」权限，将缓存目录切换到 内部存储/Music/yue',
      );
    }
    final tracks = await client.allTracks();
    if (tracks.isEmpty) {
      throw const PowerampPlaylistException('曲库为空，未生成播放列表');
    }
    // 拉取全库期间会话或流代理可能已切换：重新取当前 baseUrl，避免把旧端口写回。
    if (api != client || proxy != streamProxy) {
      throw const PowerampPlaylistException('登录会话已切换，已取消本次导出');
    }
    final base = streamProxy.baseUrl;
    if (base.isEmpty) {
      throw const PowerampPlaylistException('流代理尚未就绪，请稍后重试');
    }
    final content = buildPowerampPlaylist(tracks, base);
    final result = await writePowerampPlaylist(
      cache: cache,
      rootPath: stats.rootPath,
      content: content,
      trackCount: tracks.length,
    );
    await _setPowerampPlaylistEnabled(true);
    // 首次导出默认开启后台保活，否则切到 Poweramp 时 App 会被系统冻结导致播放失败
    if (_prefs?.getBool('poweramp_keepalive') == null) {
      try {
        await _prefs?.setBool('poweramp_keepalive', true);
      } catch (_) {}
    }
    await _syncPowerampKeepAlive();
    return result;
  }

  /// 曾导出过播放列表时，按当前流代理端口与曲库自动刷新（静默）。
  /// 成功后 5 分钟内不重复刷新；失败不占用节流窗口，下次回到前台重试，
  /// 错误信息记录在 [powerampPlaylistError] 供设置面板展示。
  Future<void> refreshPowerampPlaylistIfEnabled({bool force = false}) async {
    if (!await isPowerampPlaylistEnabled()) return;
    final now = DateTime.now();
    final last = _lastPowerampRefreshAttempt;
    if (!force &&
        last != null &&
        now.difference(last) < _powerampRefreshInterval) {
      return;
    }
    _lastPowerampRefreshAttempt = now;
    try {
      // 先快速把旧端口改为当前端口（纯本地，不依赖网络），再拉全库完整刷新。
      await patchPowerampPlaylistBaseIfNeeded();
      await exportPowerampPlaylist();
    } catch (_) {
      // 失败不占用节流窗口，下次回到前台或启动时重试。
      if (_lastPowerampRefreshAttempt == now) {
        _lastPowerampRefreshAttempt = null;
      }
    }
  }

  /// 快速本地校正：把已有播放列表中的本机流代理端口改写为当前端口。
  ///
  /// 不请求服务端，秒级完成；即使全库刷新耗时或失败，Poweramp 也能立即继续播放。
  Future<bool> patchPowerampPlaylistBaseIfNeeded() async {
    final epoch = _powerampEpoch;
    final streamProxy = proxy;
    final cache = audioCache;
    if (streamProxy == null || cache == null) return false;
    try {
      await ensureProxyReady();
      if (epoch != _powerampEpoch || proxy != streamProxy) return false;
      await cache.ensureInitialized();
      final stats = cache.stats;
      if (!stats.supported || !stats.external || stats.rootPath.isEmpty) {
        return false;
      }
      final base = streamProxy.baseUrl;
      if (base.isEmpty) return false;
      final content = await readPowerampPlaylist(
        cache: cache,
        rootPath: stats.rootPath,
      );
      if (content == null || content.isEmpty) return false;
      // 磁盘上已有播放列表：视为播放列表功能已启用（兼容 pref 丢失的升级场景）。
      if (_prefs?.getBool('poweramp_playlist_enabled') != true) {
        await _setPowerampPlaylistEnabled(true);
      }
      final rewritten = rewritePowerampPlaylistBase(content, base);
      if (rewritten == null) return false;
      if (epoch != _powerampEpoch || proxy != streamProxy) return false;
      await writePowerampPlaylist(
        cache: cache,
        rootPath: stats.rootPath,
        content: rewritten,
        trackCount: countPowerampPlaylistTracks(rewritten),
      );
      if (epoch == _powerampEpoch) {
        powerampPlaylistError = null;
        powerampPlaylistUpdatedAt = DateTime.now().millisecondsSinceEpoch;
        _notify();
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void _loadFavorites(String baseUrl, String user) {
    favorites.clear();
    final raw = _prefs?.getString(_favoritesKey(baseUrl, user));
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is Map) {
            final track = Track.fromJson(item.cast<String, dynamic>());
            if (track.id.isNotEmpty) favorites[track.id] = track;
          }
        }
      }
    } catch (_) {
      // 忽略损坏的本地收藏数据
    }
  }

  String _favoritesKey(String baseUrl, String user) =>
      'favorites::$baseUrl::$user';

  String _filterKey() =>
      'filter::${api?.baseUrl ?? serverUrl ?? ''}::${username ?? ''}';

  Map<String, dynamic>? loadSavedFilter() {
    final raw = _prefs?.getString(_filterKey());
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return decoded.cast<String, dynamic>();
    } catch (_) {
      // 忽略损坏的本地筛选记忆
    }
    return null;
  }

  Future<void> saveFilter(Map<String, dynamic> data) async {
    try {
      await _prefs?.setString(_filterKey(), jsonEncode(data));
    } catch (_) {}
  }

  Future<void> toggleFavorite(Track track) async {
    if (favorites.containsKey(track.id)) {
      favorites.remove(track.id);
    } else {
      favorites[track.id] = track;
    }
    final baseUrl = api?.baseUrl ?? serverUrl ?? '';
    final user = username ?? '';
    try {
      await _prefs?.setString(
        _favoritesKey(baseUrl, user),
        jsonEncode(favorites.values.map((t) => t.toJson()).toList()),
      );
    } catch (_) {}
    _notify();
  }

  Future<void> _disposeSession() async {
    _powerampEpoch++;
    _powerampExport = null;
    powerampPlaylistError = null;
    powerampPlaylistUpdatedAt = null;
    _lastPowerampRefreshAttempt = null;
    mediaSession?.detach();

    final oldBluetooth = _bluetoothCoordinator;
    _bluetoothCoordinator = null;
    oldBluetooth?.dispose();

    final oldLyrics = lyrics;
    lyrics = null;
    oldLyrics?.dispose();

    final oldLyricsRepo = lyricsRepository;
    lyricsRepository = null;
    oldLyricsRepo?.dispose();

    final oldPlayer = player;
    player = null;
    oldPlayer?.dispose();

    final oldConnection = connection;
    connection = null;
    oldConnection?.dispose();

    final oldProxy = proxy;
    proxy = null;
    _proxyReady = null;
    if (oldProxy != null) {
      // 必须等旧监听真正关闭，否则新代理绑定固定端口会撞上旧套接字导致端口漂移。
      try {
        await oldProxy.stop();
      } catch (_) {}
    }

    final oldApi = api;
    api = null;
    oldApi?.close();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_disposeSession());
    _update?.dispose();
    _update = null;
    playbackHistory?.dispose();
    playbackHistory = null;
    super.dispose();
  }
}
