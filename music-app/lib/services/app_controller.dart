import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cache/audio_cache.dart';
import '../lyrics/lyrics_repository.dart';
import '../models/models.dart';
import '../stream/stream_policy.dart';
import '../stream/stream_proxy.dart';
import 'api_client.dart';
import 'app_update_controller.dart';
import 'audio_route.dart';
import 'bluetooth_autoplay.dart';
import 'connection_manager.dart';
import 'daily_prefetch.dart';
import 'favorites_sync.dart';
import 'lyrics_controller.dart';
import 'media/media_session.dart';
import 'play_queue.dart';
import 'player_controller.dart';
import 'playback_history.dart';
import 'poweramp_playlist.dart';
import 'poweramp_playlist_writer.dart';
import 'stream_keepalive.dart';
import 'transcode_client.dart';

/// 应用级状态：登录会话、连接管理器、流代理、播放器与收藏（本地缓存 + 服务端同步）。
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
  StreamPolicy? streamPolicy;
  TranscodeClient? transcode;
  AppUpdateController? _update;
  FavoritesSyncController? _favoritesSyncController;
  int sessionKey = 0;

  /// 本地播放记录（设备级，登录/退出不重建）。
  PlaybackHistory? playbackHistory;

  AppUpdateController? get update => _update;

  /// 本地偏好实例（init() 后非空）；供每日推荐缓存复用，与 favorites 共用同一实例。
  SharedPreferences? get prefs => _prefs;

  Future<void>? _proxyReady;
  Future<PowerampPlaylistResult>? _powerampExport;
  BluetoothPlaybackCoordinator? _bluetoothCoordinator;
  int _powerampEpoch = 0;
  int _sessionEpoch = 0;
  Future<bool>? _favoritesReconcile;
  DateTime? _lastPowerampRefreshAttempt;
  DateTime? _streamNotFoundRefreshAt;
  Timer? _powerampRetryTimer;
  Timer? _powerampWatchTimer;
  Object? _powerampRefreshToken;
  int _powerampRetryCount = 0;

  /// 自动/手动刷新播放列表距今的节流窗口。
  static const Duration _powerampRefreshInterval = Duration(minutes: 5);

  /// 播放列表指纹缓存键（值含服务端/账号 + 曲库总数 + 首尾曲目 ID）。
  static const String _powerampFingerprintKey = 'poweramp_playlist_fingerprint';

  /// 导出失败后的自动重试：间隔 10s / 20s / 40s，最多 3 次。
  static const Duration _powerampRetryBaseDelay = Duration(seconds: 10);
  static const int _powerampMaxRetries = 3;

  /// 后台保活开启时的曲库变化轮询间隔（仅两个单条分页请求，开销很小）。
  static const Duration _powerampWatchInterval = Duration(minutes: 10);

  /// 全库并发拉取的总超时上限。
  static const Duration _powerampFetchTimeout = Duration(seconds: 120);

  /// 流代理上游 404 触发刷新播放列表的最小间隔。
  static const Duration _streamNotFoundRefreshInterval = Duration(seconds: 60);

  bool get exportingPowerampPlaylist => _powerampExport != null;

  /// 最近一次导出/刷新播放列表的错误信息（成功后为 null）。
  String? powerampPlaylistError;

  /// 最近一次成功导出/刷新播放列表的时间（毫秒时间戳）。
  int? powerampPlaylistUpdatedAt;

  /// 是否启用「后台保活」前台服务（Poweramp 播放时需要，默认导出播放列表后开启）。
  bool powerampKeepAlive = false;

  /// 是否启用蓝牙耳机自动播放/断开自动暂停（默认开启）。
  bool bluetoothAutoPlay = true;

  /// 是否启用「下一首预缓存」（默认开启）。
  bool get nextPrefetchEnabled =>
      _prefs?.getBool(kNextPrefetchEnabledPref) ?? true;

  /// 手动开关「下一首预缓存」（播放任意列表时提前缓存下一首）。
  Future<void> setNextPrefetchEnabled(bool value) async {
    try {
      await _prefs?.setBool(kNextPrefetchEnabledPref, value);
    } catch (_) {}
    if (value) {
      player?.refreshNextPrefetch();
    } else {
      audioCache?.clearPrefetch();
    }
    _notify();
  }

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
    // 缓存根据收藏状态决定下载原码率还是 128K 省流版
    audioCache?.setFavoriteResolver(isFavorite);
    streamPolicy ??= StreamPolicy();
    playbackHistory ??= PlaybackHistory(prefs: _prefs);
    final savedServer = _prefs?.getString('server_url');
    final savedUser = _prefs?.getString('username');
    var savedToken = _prefs?.getString('token');
    if (_prefs?.getBool('device_login') == true &&
        savedServer != null && savedUser != null) {
      try {
        savedToken = await _storage.read(key: _deviceKey(savedServer, savedUser));
      } catch (_) {
        savedToken = null;
      }
    }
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
      await _forgetLogin();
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
      final remember = !kIsWeb && defaultTargetPlatform == TargetPlatform.android &&
          client.baseUrl.startsWith('https://');
      final result = await client.login(username.trim(), password, remember: remember);
      client.token = result.token;
      final persistent = remember && result.token.startsWith('device_');
      if (persistent) {
        await _storage.write(key: _deviceKey(client.baseUrl, username.trim()), value: result.token);
        await _prefs?.remove('token');
      } else {
        await _prefs?.setString('token', result.token);
      }
      await _prefs?.setBool('device_login', persistent);
      await _prefs?.setString('server_url', client.baseUrl);
      await _prefs?.setString('username', username.trim());
      await _activate(client, username.trim());
    } catch (e) {
      client.close();
      rethrow;
    }
  }

  static const _storage = FlutterSecureStorage();
  String _deviceKey(String url, String user) =>
      'device_${base64Url.encode(utf8.encode(jsonEncode([url, user])))}';

  Future<void> _forgetLogin() async {
    await _prefs?.remove('token');
    if (_prefs?.getBool('device_login') == true) {
      await _prefs?.remove('device_login');
      await _storage.delete(key: _deviceKey(_prefs!.getString('server_url')!, _prefs!.getString('username')!));
    }
  }

  Future<void> logout() async {
    if (api?.token?.startsWith('device_') == true) {
      try {
        await api!.revokeDevice();
      } catch (_) {
        // 离线时仍应清除本机凭证。
      }
    }
    await _forgetLogin();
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
    final favoritesSync = FavoritesSyncController(
      prefs: _prefs,
      baseUrl: client.baseUrl,
      user: user,
      favorites: favorites,
      remote: client,
      onChanged: _onFavoritesChanged,
      migrateLegacy: (local) => _reconcileLocalFavorites(client, local),
    );
    _favoritesSyncController = favoritesSync;
    await favoritesSync.start();

    final policy = streamPolicy ??= StreamPolicy();
    policy.reset();
    final manager = ConnectionManager(api: client, policy: policy);
    final transcoder = TranscodeClient(manager.ensureTunnel);
    final streamProxy = createStreamProxy(
      cache: audioCache,
      policy: policy,
      transcode: transcoder,
    );
    streamProxy.setUpstreamNotFoundListener(_onStreamTrackNotFound);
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
      policy: policy,
      transcode: transcoder,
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
    transcode = transcoder;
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
    // 建链完成后立即预热转码能力探测，避免首次点播放时串行等待探测。
    var probingTranscode = false;
    void warmTranscodeProbe() {
      if (api != client || probingTranscode) return;
      if (!manager.isConnected || policy.transcodeSupported) return;
      if (transcoder.unsupported) return;
      probingTranscode = true;
      unawaited(() async {
        try {
          final status = await transcoder
              .refreshStatus()
              .timeout(const Duration(seconds: 4));
          if (api != client) return;
          if (status != null) policy.transcodeSupported = status.available;
        } catch (_) {
        } finally {
          probingTranscode = false;
        }
      }());
    }

    manager.addListener(warmTranscodeProbe);
    _syncFavoriteOrigDownloads();
    // 流代理就绪后：恢复后台保活；先本地秒级改写已有播放列表端口，
    // 再静默刷新播放列表（流代理端口每次启动可能变化）。
    unawaited(proxyReady.then((_) async {
      if (api != client) return;
      try {
        await _syncPowerampKeepAlive();
        if (api != client) return;
        await patchPowerampPlaylistBaseIfNeeded();
        if (api != client) return;
        await refreshPowerampPlaylistIfEnabled();
      } catch (e) {
        debugPrint('[poweramp] startup playlist refresh error: $e');
      }
    }, onError: (Object e) {
      debugPrint('[poweramp] proxy start error: $e');
    }));
    _notify();
    // 登录/恢复会话后：先对账本地收藏（曲库重命名会改变曲目 ID），
    // 再与服务端双向同步。
    unawaited(_bootstrapFavorites());
  }

  /// 启动收藏同步：先对账本地旧收藏，再上传待办并拉取服务端收藏。
  Future<void> _bootstrapFavorites() async {
    final sync = _favoritesSyncController;
    final client = api;
    if (_disposed || sync == null || client == null) return;
    await syncFavorites();
    if (_disposed || _favoritesSyncController != sync || api != client) return;
    await sync.syncNow();
  }

  /// 等待流代理就绪（登录后调用）。
  Future<void> ensureProxyReady() async {
    try {
      await _proxyReady;
    } catch (_) {}
  }

  Future<bool> isPowerampPlaylistEnabled() async {
    final stored = _prefs?.getBool('poweramp_playlist_enabled');
    if (stored == true) return true;
    // 兼容 pref 丢失/升级/被错误关闭场景：磁盘上已有播放列表时视为已启用并回写 pref，
    // 否则旧播放列表（含过期曲目 ID）将永远无法被自动刷新。
    final cache = audioCache;
    if (cache == null) return false;
    try {
      await cache.ensureInitialized();
      final stats = cache.stats;
      if (!stats.supported || !stats.external || stats.rootPath.isEmpty) {
        return false;
      }
      final exists = await powerampPlaylistFileExists(rootPath: stats.rootPath);
      if (!exists) return false;
      await _setPowerampPlaylistEnabled(true);
      return true;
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
    _syncPowerampWatchTimer();
    _notify();
  }

  Future<void> _syncPowerampKeepAlive() async {
    final enabled = _prefs?.getBool('poweramp_keepalive') ??
        await isPowerampPlaylistEnabled();
    powerampKeepAlive = enabled;
    await setStreamKeepAliveEnabled(enabled);
    _syncPowerampWatchTimer();
    _notify();
  }

  /// 后台保活开启时定时做轻量曲库指纹检查，曲库变化（如曲目 ID 改变）后重建播放列表。
  void _syncPowerampWatchTimer() {
    if (_disposed || !powerampKeepAlive || api == null) {
      _powerampWatchTimer?.cancel();
      _powerampWatchTimer = null;
      return;
    }
    if (_powerampWatchTimer != null) return;
    _powerampWatchTimer = Timer.periodic(_powerampWatchInterval, (_) {
      if (_disposed || api == null) {
        _syncPowerampWatchTimer();
        return;
      }
      unawaited(refreshPowerampPlaylistIfEnabled());
    });
  }

  void _cancelPowerampRetryTimer() {
    _powerampRetryTimer?.cancel();
    _powerampRetryTimer = null;
  }

  void _schedulePowerampRetry() {
    if (_disposed || api == null) return;
    if (_powerampRetryCount >= _powerampMaxRetries) return;
    _cancelPowerampRetryTimer();
    final attempt = _powerampRetryCount + 1;
    _powerampRetryCount = attempt;
    final delay = _powerampRetryBaseDelay * (1 << (attempt - 1));
    debugPrint(
      '[poweramp] refresh playlist retry #$attempt in ${delay.inSeconds}s',
    );
    _powerampRetryTimer = Timer(delay, () {
      _powerampRetryTimer = null;
      if (_disposed || api == null) return;
      unawaited(refreshPowerampPlaylistIfEnabled(force: true));
    });
  }

  /// 流代理上游返回 404：播放列表中的曲目 ID 可能已过期，限频触发一次刷新。
  void _onStreamTrackNotFound(String trackId) {
    if (_disposed || api == null) return;
    final now = DateTime.now();
    final last = _streamNotFoundRefreshAt;
    if (last != null &&
        now.difference(last) < _streamNotFoundRefreshInterval) {
      return;
    }
    _streamNotFoundRefreshAt = now;
    debugPrint(
      '[poweramp] stream $trackId not found upstream, refreshing playlist',
    );
    unawaited(refreshPowerampPlaylistIfEnabled(force: true));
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
        _powerampRetryCount = 0;
        _cancelPowerampRetryTimer();
        debugPrint(
          '[poweramp] playlist written: ${result.trackCount} tracks -> ${result.path}',
        );
      }
      return result;
    } catch (e) {
      if (epoch == _powerampEpoch) {
        powerampPlaylistError = e.toString();
        debugPrint('[poweramp] playlist export failed: $e');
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
    final epoch = _powerampEpoch;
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
    final tracks = await _fetchAllTracksForExport(client);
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
    final fingerprint = powerampLibraryFingerprint(tracks);
    if (epoch == _powerampEpoch && api == client && proxy == streamProxy) {
      try {
        await _prefs?.setString(
          _powerampFingerprintKey,
          _powerampFingerprintValue(client, fingerprint),
        );
      } catch (_) {}
    }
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
  ///
  /// - 先本地改写端口，再用轻量指纹（总数 + 首尾曲目 ID）判断曲库是否变化，
  ///   未变化直接跳过全库重建；
  /// - 指纹变化或旧版本无指纹时并发拉取全库重建；
  /// - 失败自动退避重试（10s/20s/40s，最多 3 次），错误记录在
  ///   [powerampPlaylistError] 供设置面板展示。
  Future<void> refreshPowerampPlaylistIfEnabled({bool force = false}) async {
    if (_disposed) return;
    if (!await isPowerampPlaylistEnabled()) return;
    if (_disposed) return;
    final now = DateTime.now();
    if (!force) {
      final last = _lastPowerampRefreshAttempt;
      if (last != null &&
          now.difference(last) < _powerampRefreshInterval) {
        return;
      }
      // 新的非重试触发（启动/回前台/定时）重置重试计数与待执行重试。
      _powerampRetryCount = 0;
      _cancelPowerampRetryTimer();
    }
    final epoch = _powerampEpoch;
    final token = Object();
    _powerampRefreshToken = token;
    _lastPowerampRefreshAttempt = now;
    bool stillCurrent() =>
        !_disposed && epoch == _powerampEpoch && _powerampRefreshToken == token;
    try {
      // 先快速把旧端口改为当前端口（纯本地，不依赖网络），再按指纹决定是否重建。
      await patchPowerampPlaylistBaseIfNeeded();
      if (!stillCurrent()) return;
      final client = api;
      if (client == null) return;
      final needRefresh = await _shouldRefreshPowerampPlaylist(client);
      if (!stillCurrent()) return;
      if (!needRefresh) {
        // 曲库未变化：仅清除旧错误并重置重试状态。
        if (powerampPlaylistError != null) {
          powerampPlaylistError = null;
          _notify();
        }
        _powerampRetryCount = 0;
        _cancelPowerampRetryTimer();
        return;
      }
      await exportPowerampPlaylist();
      if (stillCurrent()) {
        _powerampRetryCount = 0;
        _cancelPowerampRetryTimer();
      }
    } catch (e) {
      debugPrint('[poweramp] refresh playlist failed: $e');
      if (stillCurrent()) {
        // 失败不占用节流窗口，按退避自动重试；仍失败则等待下次启动/回前台。
        if (_lastPowerampRefreshAttempt == now) {
          _lastPowerampRefreshAttempt = null;
        }
        _schedulePowerampRetry();
      }
    }
  }

  Future<List<Track>> _fetchAllTracksForExport(ApiClient client) async {
    final epoch = _powerampEpoch;
    final streamProxy = proxy;
    bool canceled() =>
        _disposed ||
        epoch != _powerampEpoch ||
        api != client ||
        proxy != streamProxy;
    try {
      final tracks = await fetchAllTracksForPlaylist(
        fetchPage: (limit, offset) =>
            client.tracks(limit: limit, offset: offset),
        isCanceled: canceled,
      ).timeout(
        _powerampFetchTimeout,
        onTimeout: () => throw const PowerampPlaylistException(
          '拉取曲库超时，请检查网络后重试',
        ),
      );
      if (canceled()) {
        throw const PowerampPlaylistException('登录会话已切换，已取消本次导出');
      }
      return tracks;
    } on PowerampPlaylistException {
      rethrow;
    } on TimeoutException {
      throw const PowerampPlaylistException('拉取曲库超时，请检查网络后重试');
    } catch (e) {
      throw PowerampPlaylistException('拉取曲库失败：$e');
    }
  }

  String _powerampFingerprintValue(ApiClient client, String fingerprint) =>
      '${client.baseUrl}|${username ?? ''}|$fingerprint';

  /// 判断是否需要重建播放列表：无指纹/文件不存在/曲库指纹变化时需要。
  Future<bool> _shouldRefreshPowerampPlaylist(ApiClient client) async {
    final cache = audioCache;
    if (cache == null) return true;
    await cache.ensureInitialized();
    final stats = cache.stats;
    if (!stats.supported || !stats.external || stats.rootPath.isEmpty) {
      return true;
    }
    final exists = await powerampPlaylistFileExists(rootPath: stats.rootPath);
    if (!exists) return true;
    final stored = _prefs?.getString(_powerampFingerprintKey);
    if (stored == null || stored.isEmpty) return true;
    final current = await _currentPowerampLibraryFingerprint(client);
    if (current == null) return false; // 会话已切换，交由上层取消本次刷新
    return stored != _powerampFingerprintValue(client, current);
  }

  /// 用两个单条分页请求取曲库总数与首尾曲目 ID，生成轻量指纹。
  Future<String?> _currentPowerampLibraryFingerprint(ApiClient client) async {
    final epoch = _powerampEpoch;
    try {
      final first = await client.tracks(limit: 1, offset: 0);
      if (_disposed || epoch != _powerampEpoch || api != client) return null;
      final total = first.total < 0 ? 0 : first.total;
      final firstId = first.tracks.isEmpty ? '' : first.tracks.first.id.trim();
      if (total <= 1) {
        return powerampLibraryFingerprintByIds(
          total: total,
          firstId: total == 0 ? '' : firstId,
          lastId: total == 0 ? '' : firstId,
        );
      }
      final last = await client.tracks(limit: 1, offset: total - 1);
      if (_disposed || epoch != _powerampEpoch || api != client) return null;
      final lastId = last.tracks.isEmpty ? '' : last.tracks.first.id.trim();
      return powerampLibraryFingerprintByIds(
        total: total,
        firstId: firstId,
        lastId: lastId,
      );
    } catch (e) {
      if (_disposed || epoch != _powerampEpoch || api != client) return null;
      debugPrint('[poweramp] library fingerprint check failed: $e');
      rethrow;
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
    final sync = _favoritesSyncController;
    if (sync != null) {
      await sync.toggle(track);
      return;
    }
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
    _syncFavoriteOrigDownloads();
    _notify();
  }

  /// 收藏变化后：把新增收藏纳入原码率空闲下载，并取消已取消收藏的排队任务。
  void _onFavoritesChanged() {
    _syncFavoriteOrigDownloads();
    _notify();
  }

  void _syncFavoriteOrigDownloads() {
    final cache = audioCache;
    final conn = connection;
    if (cache == null || conn == null) return;
    cache.syncFavoriteOriginals(
      favoriteTracks,
      conn.ensureTunnel,
      policy: streamPolicy,
    );
  }

  /// 用服务端当前曲库对账本地收藏（幂等、并发去重），返回收藏是否发生变化。
  ///
  /// 曲库重命名/重建元数据后曲目 ID 会变化，本地旧的收藏 ID 在服务端查不到，
  /// 导致收藏计数与收藏列表数量不一致。对账会把失配收藏映射到新曲目 ID 并
  /// 移除已不存在的收藏；任一步网络失败则保留原收藏，不做破坏性更新。
  Future<bool> syncFavorites() {
    final running = _favoritesReconcile;
    if (running != null) return running;
    late final Future<bool> future;
    future = _syncFavoritesInternal().whenComplete(() {
      if (identical(_favoritesReconcile, future)) _favoritesReconcile = null;
    });
    _favoritesReconcile = future;
    return future;
  }

  Future<bool> _syncFavoritesInternal() async {
    if (_disposed || api == null) return false;
    final client = api;
    if (client == null || favorites.isEmpty) return false;
    final epoch = _sessionEpoch;
    bool canceled() => _disposed || epoch != _sessionEpoch || api != client;
    final snapshot = Map<String, Track>.of(favorites);
    try {
      final result = await reconcileFavorites(
        favorites: snapshot,
        fetchByIds: (ids, limit, offset) => client.tracks(
          filterQuery: {'ids': ids.join(',')},
          limit: limit,
          offset: offset,
        ),
        search: (query) =>
            client.tracks(filterQuery: {'q': query}, limit: 100),
        isCanceled: canceled,
      );
      if (canceled() || !result.changed) return false;
      // 对账期间用户手动增删了收藏：放弃本次结果，避免覆盖用户操作。
      if (!_favoritesEqual(favorites, snapshot)) return false;
      final sync = _favoritesSyncController;
      if (sync != null) {
        // 同步控制器会持久化本地缓存并记录待同步差异（旧 ID 删除/新 ID 添加）。
        await sync.applyReconciled(result.favorites);
      } else {
        favorites
          ..clear()
          ..addAll(result.favorites);
        try {
          await _prefs?.setString(
            _favoritesKey(client.baseUrl, username ?? ''),
            jsonEncode(favorites.values.map((t) => t.toJson()).toList()),
          );
        } catch (_) {}
        _syncFavoriteOrigDownloads();
        _notify();
      }
      debugPrint(
        '[favorites] synced: remapped=${result.remapped} '
        'removed=${result.removed} refreshed=${result.refreshed}',
      );
      return true;
    } catch (e) {
      debugPrint('[favorites] sync failed: $e');
      return false;
    }
  }

  /// 用当前会话的客户端对账本地旧收藏，供 FavoritesSyncController 在迁移/运行期调用。
  Future<Map<String, Track>?> _reconcileLocalFavorites(
    ApiClient client,
    Map<String, Track> local,
  ) async {
    if (_disposed || local.isEmpty) return local;
    final epoch = _sessionEpoch;
    bool canceled() => _disposed || epoch != _sessionEpoch || api != client;
    final result = await reconcileFavorites(
      favorites: local,
      fetchByIds: (ids, limit, offset) => client.tracks(
        filterQuery: {'ids': ids.join(',')},
        limit: limit,
        offset: offset,
      ),
      search: (query) => client.tracks(filterQuery: {'q': query}, limit: 100),
      isCanceled: canceled,
    );
    if (canceled()) return null;
    if (result.changed) {
      debugPrint(
        '[favorites] reconciled: remapped=${result.remapped} '
        'removed=${result.removed} refreshed=${result.refreshed}',
      );
    }
    return result.favorites;
  }

  bool _favoritesEqual(Map<String, Track> a, Map<String, Track> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      final other = b[entry.key];
      if (other == null) return false;
      if (jsonEncode(entry.value.toJson()) != jsonEncode(other.toJson())) {
        return false;
      }
    }
    return true;
  }

  Future<void> _disposeSession() async {
    audioCache?.clearIdleOriginals();
    _powerampEpoch++;
    _sessionEpoch++;
    _favoritesReconcile = null;
    final oldFavoritesSync = _favoritesSyncController;
    _favoritesSyncController = null;
    oldFavoritesSync?.dispose();
    _powerampExport = null;
    _powerampRefreshToken = null;
    _cancelPowerampRetryTimer();
    _powerampRetryCount = 0;
    _powerampWatchTimer?.cancel();
    _powerampWatchTimer = null;
    _streamNotFoundRefreshAt = null;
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

    transcode = null;

    final oldConnection = connection;
    connection = null;
    oldConnection?.dispose();
    streamPolicy?.reset();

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
