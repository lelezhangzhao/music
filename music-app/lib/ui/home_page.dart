import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';

import '../cache/audio_cache.dart';
import '../models/models.dart';
import '../models/track_filter.dart';
import '../services/app_controller.dart';
import '../services/connection_manager.dart';
import '../services/daily_prefetch.dart';
import '../services/notification_permission.dart';
import '../services/p2p_connection.dart';
import '../services/play_queue.dart';
import '../services/player_controller.dart';
import '../services/shuffle_queue.dart';
import 'cache_sheet.dart';
import 'daily_recommend_page.dart';
import 'diagnostics_sheet.dart';
import 'filter_sheet.dart';
import 'history_page.dart';
import 'player_bar.dart';
import 'profile_drawer.dart';
import 'route_observer.dart';
import 'tag_editor_sheet.dart';
import 'theme.dart';
import 'tiangong_page.dart';
import 'update_sheet.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.controller});

  final AppController controller;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage>
    with WidgetsBindingObserver, RouteAware {
  final TextEditingController _searchCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final GlobalKey<RefreshIndicatorState> _refreshKey =
      GlobalKey<RefreshIndicatorState>();
  final GlobalKey<ScaffoldState> _profileScaffoldKey =
      GlobalKey<ScaffoldState>();
  Timer? _debounce;
  AudioCache? _watchedCache;
  bool _storagePromptShown = false;
  String _lastUpdateKey = '';

  List<Track> _tracks = <Track>[];
  TrackFilter _filter = TrackFilter.defaults();
  Facets? _facets;
  int _total = 0;
  bool _loading = false;
  bool _loadingMore = false;
  String? _listError;
  int _requestSeq = 0;
  String _lastPlayerKey = '';
  String _loadedSource = '';
  Map<String, dynamic> _loadedQuery = const <String, dynamic>{};
  DateTime? _lastTracksLoadedAt;
  PlaybackMode? _lastPlayerMode;
  ModalRoute<dynamic>? _homeRoute;
  final ShuffleQueueLoader _shuffleQueueLoader = ShuffleQueueLoader();

  bool get _isHomeRouteCurrent => _homeRoute?.isCurrent ?? true;
  bool _selecting = false;
  final Set<String> _selectedIds = <String>{};
  bool _showScrollTop = false;

  static const int _pageSize = 60;
  static const double _scrollTopThreshold = 480;
  /// 从后台回到前台时自动静默刷新曲库列表的最小间隔。
  static const Duration _resumeRefreshInterval = Duration(seconds: 30);
  static bool _notificationChecked = false;

  @override
  void initState() {
    super.initState();
    final controller = widget.controller;
    controller.addListener(_onExternalChange);
    controller.connection?.addListener(_onExternalChange);
    controller.player?.addListener(_onPlayerChange);
    _lastPlayerMode = controller.player?.mode;
    controller.update?.addListener(_onUpdateChange);
    WidgetsBinding.instance.addObserver(this);
    _bindAudioCache();
    _scrollCtrl.addListener(_onScroll);
    final saved = controller.loadSavedFilter();
    if (saved != null) {
      try {
        _filter = TrackFilter.fromJson(saved);
        // 旧版本保存的空筛选或仅排序偏好：补上默认「华语」语种，
        // 已有搜索词、收藏等有效筛选时保持不变。
        if (!_filter.hasAnyCondition) {
          _filter.langs.addAll(kDefaultFilterLangs);
        }
      } catch (_) {
        // 忽略无法解析的历史筛选，回退到默认中文筛选
        _filter = TrackFilter.defaults();
      }
    } else {
      _filter = TrackFilter.defaults();
    }
    final restoredQuery = _filter.query;
    if (restoredQuery.isNotEmpty) {
      _searchCtrl.value = TextEditingValue(
        text: restoredQuery,
        selection: TextSelection.collapsed(offset: restoredQuery.length),
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _bootstrap());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of<dynamic>(context);
    if (route == null || identical(route, _homeRoute)) return;
    if (_homeRoute != null) appRouteObserver.unsubscribe(this);
    _homeRoute = route;
    appRouteObserver.subscribe(this, route);
  }

  @override
  void didPopNext() {
    // 从歌词/每日推荐/播放记录等页面返回首页时，确保随机队列与当前列表对齐。
    _syncShuffleQueueWithList();
    // 曲库可能在后台保活期间更新，返回首页时补一次静默刷新。
    unawaited(_refreshOnResume());
  }

  @override
  void dispose() {
    if (_homeRoute != null) {
      appRouteObserver.unsubscribe(this);
      _homeRoute = null;
    }
    _debounce?.cancel();
    widget.controller.removeListener(_onExternalChange);
    widget.controller.connection?.removeListener(_onExternalChange);
    widget.controller.player?.removeListener(_onPlayerChange);
    widget.controller.update?.removeListener(_onUpdateChange);
    WidgetsBinding.instance.removeObserver(this);
    _watchedCache?.removeListener(_onAudioCacheChange);
    _scrollCtrl.removeListener(_onScroll);
    _searchCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      // 切后台/退到后台时立即落盘播放进度，防止进程被回收或覆盖安装后丢失。
      widget.controller.player?.persistSnapshot();
    }
    // 从系统授权页返回后重新检测缓存目录（内部存储/Music/yue）。
    if (state == AppLifecycleState.resumed) {
      // 回到前台时确认隧道仍然可用：长时间后台后连接可能已失效，
      // 提前探测并在失效时重建，避免首次点播放卡在上游超时。
      final connection = widget.controller.connection;
      if (connection != null) unawaited(connection.checkAlive());
      widget.controller.audioCache?.reloadLocation();
      // 回到前台时静默刷新 Poweramp 播放列表（5 分钟内节流，失败可见）
      unawaited(widget.controller.refreshPowerampPlaylistIfEnabled());
      // 后台保活期间曲库可能已重建/更新，回到前台时静默刷新当前列表。
      unawaited(_refreshOnResume());
      // 从「安装未知应用」授权页返回后，若已授权则自动继续热更新安装
      unawaited(widget.controller.update?.handleAppResumed());
    }
  }

  void _bindAudioCache() {
    final cache = widget.controller.audioCache;
    if (identical(cache, _watchedCache)) return;
    _watchedCache?.removeListener(_onAudioCacheChange);
    _watchedCache = cache;
    _watchedCache?.addListener(_onAudioCacheChange);
    if (cache != null) _scheduleStoragePrompt();
  }

  void _onAudioCacheChange() {
    if (!mounted) return;
    setState(() {});
    _scheduleStoragePrompt();
  }

  /// 启动时若缓存因缺少授权落在私有目录，提示一次并给出授权入口。
  void _scheduleStoragePrompt() {
    if (_storagePromptShown) return;
    final cache = widget.controller.audioCache;
    final stats = cache?.stats;
    if (cache == null || stats == null || !stats.supported) return;
    if (!stats.needsPermission) return;
    _storagePromptShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('缓存暂存应用私有目录，授权后可改存 内部存储/Music/yue'),
          duration: const Duration(seconds: 8),
          action: SnackBarAction(
            label: '去授权',
            onPressed: () {
              cache.requestStorageAccess();
            },
          ),
        ),
      );
    });
  }

  void _onExternalChange() {
    _bindAudioCache();
    if (mounted) setState(() {});
  }

  void _onPlayerChange() {
    final player = widget.controller.player;
    if (player == null) return;
    final mode = player.mode;
    final modeChanged = _lastPlayerMode != mode;
    _lastPlayerMode = mode;
    if (modeChanged && mode == PlaybackMode.shuffle) {
      _syncShuffleQueueWithList();
    }
    final key = '${player.current?.id}:${player.playing}';
    if (key != _lastPlayerKey) {
      _lastPlayerKey = key;
      if (mounted) setState(() {});
    }
  }

  void _onUpdateChange() {
    final update = widget.controller.update;
    if (update == null) return;
    final key =
        '${update.hasUpdate}:${update.stage}:${update.release?.versionCode}'
        ':${update.current?.versionCode}';
    if (key != _lastUpdateKey) {
      _lastUpdateKey = key;
      if (mounted) setState(() {});
    }
  }

  Future<void> _bootstrap() async {
    unawaited(_checkNotificationOnStart());
    unawaited(widget.controller.update?.autoCheck());
    final connection = widget.controller.connection;
    if (connection != null && !connection.isConnected) {
      unawaited(connection.connect());
    }
    await Future.wait([_loadTracks(reset: true), _loadFacets()]);
  }

  /// 打开 App 时检测通知是否被系统允许，未允许则跳转系统通知设置页让用户点允许。
  /// 每次进程启动只检测一次，避免从设置页返回后反复跳转。
  Future<void> _checkNotificationOnStart() async {
    if (_notificationChecked) return;
    _notificationChecked = true;
    try {
      if (await isNotificationEnabled()) return;
      await openNotificationSettings();
    } catch (_) {
      // 检测/跳转失败不影响主流程
    }
  }

  Future<void> _loadFacets() async {
    final api = widget.controller.api;
    if (api == null) return;
    if (_filter.favoritesOnly && widget.controller.favorites.isEmpty) {
      if (mounted) setState(() => _facets = const Facets());
      return;
    }
    try {
      final f = await api.facets(
        filterQuery: _filter.toQuery(
          favoriteIds: _filter.favoritesOnly
              ? widget.controller.favorites.keys.toList()
              : null,
        ),
      );
      if (!mounted) return;
      setState(() => _facets = f);
    } catch (_) {
      // 分面加载失败不阻塞主列表
    }
  }

  Map<String, dynamic> _currentFilterQuery() => _filter.toQuery(
        favoriteIds: _filter.favoritesOnly
            ? (widget.controller.favorites.keys.toList()..sort())
            : null,
      );

  Future<void> _loadTracks({required bool reset}) async {
    final api = widget.controller.api;
    if (api == null) return;
    if (!reset && (_loadingMore || _tracks.length >= _total)) return;
    final query = _currentFilterQuery();
    final source = filterQueueSource(query);
    if (_filter.favoritesOnly && widget.controller.favorites.isEmpty) {
      _requestSeq++;
      setState(() {
        _loadedSource = source;
        _loadedQuery = query;
        _tracks = <Track>[];
        _total = 0;
        _loading = false;
        _loadingMore = false;
        _listError = null;
      });
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _syncScrollTopButton());
      return;
    }
    final seq = ++_requestSeq;
    setState(() {
      if (reset) {
        _loading = true;
        _loadingMore = false;
        _listError = null;
      } else {
        _loadingMore = true;
      }
    });
    try {
      final page = await api.tracks(
        filterQuery: query,
        limit: _pageSize,
        offset: reset ? 0 : _tracks.length,
      );
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        if (reset) {
          _tracks = page.tracks;
          _loadedSource = source;
          _loadedQuery = query;
        } else {
          _tracks = [..._tracks, ...page.tracks];
        }
        _total = page.total;
        _loading = false;
        _loadingMore = false;
        _listError = null;
        _lastTracksLoadedAt = DateTime.now();
      });
      if (reset) {
        WidgetsBinding.instance
            .addPostFrameCallback((_) => _syncScrollTopButton());
        _syncShuffleQueueWithList();
      }
    } catch (e) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
        _listError = e.toString();
      });
    }
  }

  Future<void> _applyFilter() async {
    unawaited(widget.controller.saveFilter(_filter.toJson()));
    setState(() {
      _selecting = false;
      _selectedIds.clear();
    });
    await Future.wait([_loadTracks(reset: true), _loadFacets()]);
  }

  Future<void> _reloadAfterTags() async {
    await Future.wait([_loadTracks(reset: true), _loadFacets()]);
  }

  /// 回到前台/返回首页时，若距上次加载已超过节流间隔，静默重载最新曲库。
  ///
  /// 只刷新仍停留在首屏的列表，避免打断用户已翻阅多页的浏览位置。
  Future<void> _refreshOnResume() async {
    if (!mounted || !_isHomeRouteCurrent) return;
    if (_loading || _loadingMore || _selecting) return;
    if (_tracks.length > _pageSize) return;
    final last = _lastTracksLoadedAt;
    if (last != null &&
        DateTime.now().difference(last) < _resumeRefreshInterval) {
      return;
    }
    await _reloadAfterTags();
  }

  void _onSearchChanged(String value) {
    final term = value.trim();
    if (_filter.query == term) return;
    setState(() => _filter.query = term);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      if (mounted) _applyFilter();
    });
  }

  void _onScroll() {
    _syncScrollTopButton();
    if (_loading || _loadingMore || _listError != null) return;
    if (_tracks.length >= _total) return;
    final scroll = _scrollCtrl;
    if (!scroll.hasClients) return;
    final position = scroll.position;
    if (position.pixels >= position.maxScrollExtent - 400) {
      _loadTracks(reset: false);
    }
  }

  /// 列表滚动超过阈值时显示右下角「顶部 | 刷新」悬浮胶囊。
  void _syncScrollTopButton() {
    if (!mounted) return;
    final visible =
        _scrollCtrl.hasClients && _scrollCtrl.offset > _scrollTopThreshold;
    if (visible == _showScrollTop) return;
    // 列表重置导致滚动位置在布局阶段被修正时，推迟到帧后再 setState。
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _syncScrollTopButton());
      return;
    }
    setState(() => _showScrollTop = visible);
  }

  Future<void> _scrollToTop() async {
    final scroll = _scrollCtrl;
    if (!scroll.hasClients) return;
    final position = scroll.position;
    final target = position.minScrollExtent;
    if (position.pixels <= target + 0.5) return;
    // 超过 4 屏的超长列表直接跳顶，避免长距离滚动卡顿。
    if (position.pixels - target > position.viewportDimension * 4) {
      scroll.jumpTo(target);
      return;
    }
    await scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
  }

  void _backToTop() {
    unawaited(_scrollToTop());
  }

  Future<void> _backToTopAndRefresh() async {
    await _scrollToTop();
    if (!mounted) return;
    final indicator = _refreshKey.currentState;
    if (indicator == null) {
      await _refresh();
      return;
    }
    unawaited(indicator.show());
  }

  Future<void> _refresh() async {
    final connection = widget.controller.connection;
    if (connection != null) {
      unawaited(connection.reconnectNow());
    }
    await _reloadAfterTags();
  }

  void _playTrack(Track track) {
    final index = _tracks.indexWhere((t) => t.id == track.id);
    if (index < 0) return;
    final player = widget.controller.player;
    if (player == null) return;
    final source = _loadedSource;
    if (source.isNotEmpty &&
        player.queueSource == source &&
        (_total <= 0 || player.queueLength >= _total)) {
      // 队列已经是当前筛选结果的全量曲目：直接复用，避免重复拉取。
      final queue = player.queue;
      final fullIndex = queue.indexWhere((t) => t.id == track.id);
      if (fullIndex >= 0) {
        unawaited(player.playFrom(queue, fullIndex, source: source));
        return;
      }
    }
    unawaited(player.playFrom(_tracks, index, source: source));
    _syncShuffleQueueWithList();
  }

  /// 随机播放时确保播放队列跟随首页当前筛选/收藏列表。
  ///
  /// 队列来源与当前列表不一致时先绑定到当前列表（当前曲目仍在列表中则
  /// 保留，否则随机选一首），再异步补全为当前筛选条件下的全量曲目。
  void _syncShuffleQueueWithList() {
    final player = widget.controller.player;
    final api = widget.controller.api;
    if (player == null || api == null) return;
    // 每日推荐队列的下一首预取依赖其来源标识，首页随机同步不改写它。
    if (dailyQueueDateOf(player.queueSource) != null) return;
    if (player.mode != PlaybackMode.shuffle) return;
    if (!_isHomeRouteCurrent) return;
    // 还没有任何播放内容时不预选曲目，等用户点歌或起播后再同步队列。
    if (player.current == null) return;
    final source = _loadedSource;
    if (source.isEmpty || _tracks.isEmpty) return;
    final legacyAdopt = player.queueSource == null &&
        !player.queueSourceTracked &&
        player.queueLength > 0;
    if (player.queueSource != source && !legacyAdopt) {
      player.bindQueue(_tracks, source: source);
    }
    _ensureFullShuffleQueue(
      source: source,
      query: _loadedQuery,
      expectedTotal: _total,
      adopt: legacyAdopt,
    );
  }

  /// 随机播放时把队列从已加载的首屏分页扩展为当前筛选条件下的全量曲目，
  /// 避免随机播放只在前几十首里洗牌、反复命中同一批歌曲。
  void _ensureFullShuffleQueue({
    required String source,
    required Map<String, dynamic> query,
    required int expectedTotal,
    bool adopt = false,
  }) {
    final player = widget.controller.player;
    final api = widget.controller.api;
    if (player == null || api == null || source.isEmpty) return;
    if (source != _loadedSource) return;
    final canAdopt = adopt &&
        player.queueSource == null &&
        !player.queueSourceTracked &&
        player.queueLength > 0;
    if (player.queueSource != source && !canAdopt) return;
    if (expectedTotal > 0 && player.queueLength >= expectedTotal) return;
    unawaited(_shuffleQueueLoader.expand(
      target: player,
      source: source,
      expectedTotal: expectedTotal,
      adopt: canAdopt,
      fetchPage: (limit, offset) =>
          api.tracks(filterQuery: query, limit: limit, offset: offset),
      isCurrent: () =>
          mounted &&
          identical(widget.controller.player, player) &&
          identical(widget.controller.api, api) &&
          _loadedSource == source &&
          player.mode == PlaybackMode.shuffle &&
          _isHomeRouteCurrent,
    ));
  }

  Future<void> _toggleFavorite(Track track) async {
    await widget.controller.toggleFavorite(track);
    if (!mounted || !_filter.favoritesOnly) return;
    unawaited(_reloadAfterTags());
  }

  Future<void> _openFilterSheet() async {
    final result = await showFilterSheet(
      context,
      controller: widget.controller,
      filter: _filter,
    );
    if (!mounted || result == null) return;
    final term = _filter.query;
    setState(() {
      _filter = result;
      _filter.query = term;
    });
    await _applyFilter();
  }

  void _toggleFavoritesOnly() {
    setState(() => _filter.favoritesOnly = !_filter.favoritesOnly);
    if (_filter.favoritesOnly) {
      unawaited(_reloadFavoritesView());
    } else {
      unawaited(_applyFilter());
    }
  }

  void _setSort(String value) {
    if (_filter.sort == value) return;
    setState(() => _filter.sort = value);
    _applyFilter();
  }

  void _removeChip(FilterChipEntry entry) {
    setState(() {
      if (entry.dimension == 'query') {
        _searchCtrl.clear();
        _filter.query = '';
      } else {
        _filter.removeDimension(entry.dimension, entry.value);
      }
    });
    _applyFilter();
  }

  void _clearAllFilters() {
    _debounce?.cancel();
    _searchCtrl.clear();
    setState(() {
      _filter.clearDimensions();
      _filter.query = '';
      _selecting = false;
      _selectedIds.clear();
    });
    _applyFilter();
  }

  void _toggleSelecting() {
    setState(() {
      _selecting = !_selecting;
      if (!_selecting) _selectedIds.clear();
    });
  }

  void _toggleSelect(Track track) {
    setState(() {
      if (!_selecting) {
        _selecting = true;
        _selectedIds.add(track.id);
        return;
      }
      if (!_selectedIds.remove(track.id)) {
        _selectedIds.add(track.id);
      }
    });
  }

  List<Track> get _selectedTracks =>
      _tracks.where((t) => _selectedIds.contains(t.id)).toList();

  Future<void> _editTags(List<Track> tracks) async {
    if (tracks.isEmpty) return;
    await showTagEditorSheet(
      context,
      controller: widget.controller,
      tracks: tracks,
      facets: _facets,
      onChanged: _reloadAfterTags,
    );
  }

  Future<void> _openCacheSheet() async {
    await showCacheSheet(context, controller: widget.controller);
  }

  Future<void> _openPlaybackHistory() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlaybackHistoryPage(controller: widget.controller),
      ),
    );
  }

  Future<void> _openDailyRecommend() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DailyRecommendPage(controller: widget.controller),
      ),
    );
  }

  Future<void> _openTiangong() async {
    final api = widget.controller.api;
    if (api == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TiangongPage(
          api: api,
          username: widget.controller.username,
        ),
      ),
    );
  }

  void _toggleProfileDrawer() {
    FocusManager.instance.primaryFocus?.unfocus();
    final state = _profileScaffoldKey.currentState;
    if (state == null) return;
    if (state.isDrawerOpen) {
      state.closeDrawer();
    } else {
      state.openDrawer();
    }
  }

  void _handleProfileAction(ProfileAction action) {
    _profileScaffoldKey.currentState?.closeDrawer();
    switch (action) {
      case ProfileAction.dailyRecommend:
        unawaited(_openDailyRecommend());
        break;
      case ProfileAction.history:
        unawaited(_openPlaybackHistory());
        break;
      case ProfileAction.favorites:
        unawaited(_showFavorites());
        break;
      case ProfileAction.cache:
        unawaited(_openCacheSheet());
        break;
      case ProfileAction.diagnostics:
        unawaited(_openDiagnosticsSheet());
        break;
      case ProfileAction.tiangong:
        unawaited(_openTiangong());
        break;
      case ProfileAction.update:
        unawaited(_openUpdateSheet());
        break;
      case ProfileAction.logout:
        unawaited(_confirmLogout());
        break;
    }
  }

  /// 切换到「我的收藏」视图：清空其它筛选条件只保留收藏过滤。
  Future<void> _showFavorites() async {
    _debounce?.cancel();
    _searchCtrl.clear();
    setState(() {
      _filter.clearDimensions();
      _filter.query = '';
      _filter.favoritesOnly = true;
      _selecting = false;
      _selectedIds.clear();
    });
    await _reloadFavoritesView();
  }

  /// 加载收藏视图的同时后台对账本地收藏与服务端曲库（曲库重命名会改变曲目 ID），
  /// 对账完成且收藏有变化时重新加载列表，避免「收藏计数 2 但列表只有 1 首」。
  Future<void> _reloadFavoritesView() async {
    final sync = widget.controller.syncFavorites();
    await _applyFilter();
    if (!mounted || !_filter.favoritesOnly) return;
    if (await sync && mounted && _filter.favoritesOnly) {
      await _applyFilter();
    }
  }

  Future<void> _openUpdateSheet() async {
    final update = widget.controller.update;
    if (update == null) return;
    await showUpdateSheet(context, controller: update);
  }

  Future<void> _openDiagnosticsSheet() async {
    final controller = widget.controller;
    final connection = controller.connection;
    if (connection == null) return;
    await showDiagnosticsSheet(
      context,
      connection: connection,
      policy: controller.streamPolicy,
      transcode: controller.transcode,
    );
  }

  Future<void> _confirmLogout() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        title:
            const Text('退出登录', style: TextStyle(color: AppColors.textPrimary)),
        content: const Text(
          '退出后将断开与本地代理的 P2P 连接，确定继续吗？',
          style: TextStyle(color: AppColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.controller.logout();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final connection = controller.connection;
    final player = controller.player;
    if (connection == null || player == null) {
      return const Scaffold(body: SizedBox.shrink());
    }
    final chips = _allChips();
    return Scaffold(
      key: _profileScaffoldKey,
      drawer: ProfileDrawer(
        controller: controller,
        onAction: _handleProfileAction,
        onClose: () => _profileScaffoldKey.currentState?.closeDrawer(),
      ),
      drawerScrimColor: const Color(0x990B0D12),
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFF0B0D12), Color(0xFF10131C)],
          ),
        ),
        child: SafeArea(
          child: Column(
            children: [
              _buildHeader(controller, connection),
              _buildSearchBar(),
              _buildToolbar(controller),
              if (chips.isNotEmpty) _buildActiveChips(chips),
              _buildCountRow(),
              Expanded(child: _buildList(controller, player)),
              if (_selecting) _buildSelectionBar(),
              PlayerBar(
                player: player,
                lyrics: controller.lyrics,
                controller: controller,
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<FilterChipEntry> _allChips() {
    final out = <FilterChipEntry>[];
    final term = _filter.query.trim();
    if (term.isNotEmpty) {
      out.add(FilterChipEntry(
        dimension: 'query',
        dimensionLabel: '搜索',
        value: term,
        label: '搜索',
        displayLabel: '“$term”',
      ));
    }
    out.addAll(_filter.activeChips());
    return out;
  }

  Widget _buildHeader(AppController controller, ConnectionManager connection) {
    final update = controller.update;
    final hasUpdate = update?.hasUpdate == true;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 6, 6),
      child: Row(
        children: [
          Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(11),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _toggleProfileDrawer,
              child: Ink.image(
                image: const AssetImage('assets/logo.png'),
                width: 40,
                height: 40,
                fit: BoxFit.cover,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '本地曲库',
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                  ),
                ),
                Text(
                  '${controller.username ?? ''} · 音乐保存在本地',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          _ConnectionPill(
            connection: connection,
            onTap: () => unawaited(_openDiagnosticsSheet()),
          ),
          IconButton(
            tooltip: '刷新曲库 / 重连',
            onPressed: _refresh,
            icon: const Icon(
              Icons.refresh_rounded,
              color: AppColors.textSecondary,
            ),
          ),
          PopupMenuButton<String>(
            tooltip: '更多',
            position: PopupMenuPosition.under,
            offset: const Offset(0, 6),
            color: AppColors.surfaceHigh,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(color: AppColors.border),
            ),
            onSelected: (value) {
              switch (value) {
                case 'update':
                  unawaited(_openUpdateSheet());
                  break;
                case 'cache':
                  unawaited(_openCacheSheet());
                  break;
                case 'logout':
                  unawaited(_confirmLogout());
                  break;
              }
            },
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                const Icon(
                  Icons.more_vert_rounded,
                  color: AppColors.textSecondary,
                ),
                if (hasUpdate)
                  Positioned(
                    right: -1,
                    top: -1,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                        color: AppColors.danger,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            ),
            itemBuilder: (context) => [
              if (update?.supported == true)
                PopupMenuItem<String>(
                  value: 'update',
                  height: 40,
                  child: Row(
                    children: [
                      const Icon(
                        Icons.system_update_rounded,
                        size: 18,
                        color: AppColors.textSecondary,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        hasUpdate ? '应用更新（有新版本）' : '应用更新',
                        style: TextStyle(
                          fontSize: 13.5,
                          color: hasUpdate
                              ? AppColors.accent
                              : AppColors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
              const PopupMenuItem<String>(
                value: 'cache',
                height: 40,
                child: Row(
                  children: [
                    Icon(
                      Icons.sd_storage_rounded,
                      size: 18,
                      color: AppColors.textSecondary,
                    ),
                    SizedBox(width: 10),
                    Text(
                      '缓存设置',
                      style: TextStyle(
                        fontSize: 13.5,
                        color: AppColors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
              const PopupMenuItem<String>(
                value: 'logout',
                height: 40,
                child: Row(
                  children: [
                    Icon(
                      Icons.logout_rounded,
                      size: 18,
                      color: AppColors.danger,
                    ),
                    SizedBox(width: 10),
                    Text(
                      '退出登录',
                      style: TextStyle(
                        fontSize: 13.5,
                        color: AppColors.danger,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: TextField(
        controller: _searchCtrl,
        onChanged: _onSearchChanged,
        textInputAction: TextInputAction.search,
        style: const TextStyle(color: AppColors.textPrimary),
        decoration: InputDecoration(
          hintText: '搜索歌曲、歌手、专辑、标签',
          prefixIcon: const Icon(
            Icons.search_rounded,
            color: AppColors.textSecondary,
          ),
          suffixIcon: _searchCtrl.text.isEmpty
              ? null
              : IconButton(
                  tooltip: '清空',
                  onPressed: () {
                    _searchCtrl.clear();
                    _onSearchChanged('');
                  },
                  icon: const Icon(
                    Icons.close_rounded,
                    color: AppColors.textSecondary,
                    size: 20,
                  ),
                ),
        ),
      ),
    );
  }

  Widget _buildToolbar(AppController controller) {
    final active = _filter.activeCount;
    return SizedBox(
      height: 36,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          _ToolbarButton(
            icon: Icons.tune_rounded,
            label: active > 0 ? '筛选 $active' : '筛选',
            active: active > 0,
            onTap: _openFilterSheet,
          ),
          const SizedBox(width: 8),
          _ToolbarButton(
            icon: _filter.favoritesOnly
                ? Icons.favorite_rounded
                : Icons.favorite_border_rounded,
            label: '收藏 ${controller.favorites.length}',
            active: _filter.favoritesOnly,
            onTap: _toggleFavoritesOnly,
          ),
          const SizedBox(width: 8),
          PopupMenuButton<String>(
            initialValue: _filter.sort,
            color: AppColors.surfaceHigh,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(color: AppColors.border),
            ),
            onSelected: _setSort,
            itemBuilder: (context) => [
              for (final option in kSortOptions)
                PopupMenuItem<String>(
                  value: option.value,
                  height: 40,
                  child: Row(
                    children: [
                      Icon(
                        option.value == _filter.sort
                            ? Icons.check_rounded
                            : Icons.remove,
                        size: 16,
                        color: option.value == _filter.sort
                            ? AppColors.accent
                            : Colors.transparent,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        option.label,
                        style: TextStyle(
                          fontSize: 13.5,
                          color: option.value == _filter.sort
                              ? AppColors.accent
                              : AppColors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            child: _Pill(
              icon: Icons.sort_rounded,
              label: '排序·${sortLabel(_filter.sort)}',
              active: _filter.sort != 'default',
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveChips(List<FilterChipEntry> chips) {
    return SizedBox(
      height: 38,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
        children: [
          for (final chip in chips)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: _SelectedChip(
                label: chip.text,
                onDeleted: () => _removeChip(chip),
              ),
            ),
          TextButton(
            onPressed: _clearAllFilters,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              foregroundColor: AppColors.textSecondary,
            ),
            child: const Text('清除全部', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget _buildCountRow() {
    final hasCondition = _filter.hasAnyCondition;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Row(
        children: [
          if (_loading)
            const SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(
                strokeWidth: 1.8,
                color: AppColors.accent,
              ),
            )
          else
            const Icon(
              Icons.music_note_rounded,
              size: 13,
              color: AppColors.textSecondary,
            ),
          const SizedBox(width: 5),
          Text(
            hasCondition ? '筛选结果 $_total 首' : '共 $_total 首',
            style: const TextStyle(
              fontSize: 12,
              color: AppColors.textSecondary,
            ),
          ),
          if (_filter.activeCount > 0) ...[
            const SizedBox(width: 8),
            Text(
              '已选 ${_filter.activeCount} 项',
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.accent,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          const Spacer(),
          if (_filter.sort != 'default')
            Text(
              '排序：${sortLabel(_filter.sort)}',
              style: const TextStyle(
                fontSize: 11.5,
                color: AppColors.textSecondary,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildList(AppController controller, PlayerController player) {
    if (_loading && _tracks.isEmpty) {
      return const Center(
        child: CircularProgressIndicator(color: AppColors.accent),
      );
    }
    if (_listError != null && _tracks.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.cloud_off_rounded,
                size: 44,
                color: AppColors.textSecondary,
              ),
              const SizedBox(height: 12),
              const Text(
                '加载曲库失败',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _listError!,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: () => _loadTracks(reset: true),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (_tracks.isEmpty) {
      final favoritesEmpty =
          _filter.favoritesOnly && controller.favorites.isEmpty;
      final String message;
      if (favoritesEmpty) {
        message = _filter.hasAnyCondition && _filter.activeCount > 1
            ? '收藏中没有符合筛选条件的歌曲'
            : '还没有收藏歌曲';
      } else if (_filter.hasAnyCondition) {
        message = '没有符合筛选条件的歌曲';
      } else {
        message = '曲库中还没有歌曲';
      }
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _filter.favoritesOnly
                  ? Icons.favorite_border_rounded
                  : Icons.music_off_rounded,
              size: 48,
              color: AppColors.textSecondary,
            ),
            const SizedBox(height: 12),
            Text(
              message,
              style: const TextStyle(
                fontSize: 14,
                color: AppColors.textSecondary,
              ),
            ),
            if (_filter.hasAnyCondition) ...[
              const SizedBox(height: 14),
              OutlinedButton.icon(
                onPressed: _clearAllFilters,
                icon: const Icon(Icons.filter_alt_off_rounded, size: 17),
                label: const Text('清除筛选条件'),
              ),
            ],
          ],
        ),
      );
    }
    return Stack(
      children: [
        RefreshIndicator(
          key: _refreshKey,
          color: AppColors.accent,
          backgroundColor: AppColors.surfaceHigh,
          onRefresh: _refresh,
          child: ListView.builder(
            controller: _scrollCtrl,
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 72),
            itemCount: _tracks.length + 1,
            itemBuilder: (context, index) {
              if (index >= _tracks.length) {
                return _buildFooter(_tracks.length);
              }
              final track = _tracks[index];
              final isCurrent = player.current?.id == track.id;
              return _TrackTile(
                track: track,
                index: index,
                isCurrent: isCurrent,
                isPlaying: isCurrent && player.playing,
                isFavorite: controller.isFavorite(track.id),
                selecting: _selecting,
                selected: _selectedIds.contains(track.id),
                onTap: () =>
                    _selecting ? _toggleSelect(track) : _playTrack(track),
                onLongPress: () => _editTags([track]),
                onToggleFavorite: () => _toggleFavorite(track),
                onEditTags: () => _editTags([track]),
                onStartSelect: () => _toggleSelect(track),
              );
            },
          ),
        ),
        Positioned(
          right: 16,
          bottom: 16,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 150),
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            transitionBuilder: (child, animation) => FadeTransition(
              opacity: animation,
              child: ScaleTransition(
                scale: Tween<double>(begin: 0.9, end: 1).animate(animation),
                alignment: Alignment.bottomRight,
                child: child,
              ),
            ),
            child: _showScrollTop && !_selecting
                ? _buildScrollTopBar()
                : const SizedBox.shrink(),
          ),
        ),
      ],
    );
  }

  Widget _buildScrollTopBar() {
    return Material(
      key: const ValueKey('scroll-top-bar'),
      color: AppColors.surfaceHigh,
      elevation: 8,
      shadowColor: Colors.black.withValues(alpha: 0.5),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(
          color: AppColors.accent.withValues(alpha: 0.85),
          width: 1.6,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _ScrollTopSegment(
            icon: Icons.arrow_upward_rounded,
            label: '顶部',
            tooltip: '回到顶部',
            onTap: _backToTop,
          ),
          Container(width: 1, height: 20, color: AppColors.border),
          _ScrollTopSegment(
            icon: Icons.refresh_rounded,
            label: '刷新',
            tooltip: '回到顶部并刷新歌单',
            color: const Color(0xFFC4B5FD),
            onTap: _backToTopAndRefresh,
          ),
        ],
      ),
    );
  }

  Widget _buildFooter(int loaded) {
    if (_loadingMore) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: AppColors.accent,
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Center(
        child: Text(
          loaded >= _total
              ? '已加载全部 $loaded 首'
              : '已加载 $loaded / $_total 首，继续下滑加载更多',
          style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
        ),
      ),
    );
  }

  Widget _buildSelectionBar() {
    final allSelected =
        _tracks.isNotEmpty && _selectedIds.length >= _tracks.length;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 6, 12, 6),
      decoration: const BoxDecoration(
        color: AppColors.surfaceHigh,
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: Row(
        children: [
          Text(
            '已选 ${_selectedIds.length} 首',
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.accent,
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            onPressed: () {
              setState(() {
                if (allSelected) {
                  _selectedIds.clear();
                } else {
                  _selectedIds.addAll(_tracks.map((e) => e.id));
                }
              });
            },
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 30),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(
              allSelected ? '取消全选' : '全选当前',
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
          const Spacer(),
          FilledButton.icon(
            onPressed:
                _selectedIds.isEmpty ? null : () => _editTags(_selectedTracks),
            icon: const Icon(Icons.sell_outlined, size: 16),
            label: const Text('打标签'),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              minimumSize: const Size(0, 34),
            ),
          ),
          const SizedBox(width: 4),
          TextButton(
            onPressed: _toggleSelecting,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 30),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('取消', style: TextStyle(fontSize: 12.5)),
          ),
        ],
      ),
    );
  }
}

class _ConnectionPill extends StatelessWidget {
  const _ConnectionPill({required this.connection, this.onTap});

  final ConnectionManager connection;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    Color color;
    String label;
    bool spinning = false;

    switch (connection.status) {
      case LinkStatus.connected:
        if (connection.mode == LinkMode.relay) {
          color = AppColors.warning;
          label = '中继';
        } else if (connection.mode == LinkMode.direct) {
          color = AppColors.success;
          label = 'P2P 直连';
        } else {
          color = AppColors.success;
          label = '已连接';
        }
        break;
      case LinkStatus.connecting:
        color = AppColors.accent2;
        label = '连接中';
        spinning = true;
        break;
      case LinkStatus.reconnecting:
        color = AppColors.warning;
        label = '重连中';
        spinning = true;
        break;
      case LinkStatus.failed:
        color = AppColors.danger;
        label = '未连接';
        break;
      case LinkStatus.idle:
        color = AppColors.textSecondary;
        label = '未连接';
        break;
    }

    return Tooltip(
      message: () {
        final err = connection.error;
        final base = connection.isConnected
            ? '与本地 music-agent 的 WebRTC DataChannel 已建立\n点击查看连接诊断'
            : '点击立即重试连接';
        return err == null ? base : '$base\n$err';
      }(),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: connection.isConnected
            ? onTap
            : () {
                connection.reconnectNow();
              },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: color.withValues(alpha: 0.35)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (spinning)
                SizedBox(
                  width: 10,
                  height: 10,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.8,
                    color: color,
                  ),
                )
              else
                Container(
                  width: 8,
                  height: 8,
                  decoration:
                      BoxDecoration(color: color, shape: BoxShape.circle),
                ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.icon, required this.label, required this.active});

  final IconData icon;
  final String label;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: active
            ? AppColors.accent.withValues(alpha: 0.22)
            : AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: active
              ? AppColors.accent.withValues(alpha: 0.8)
              : AppColors.border,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon,
              size: 14,
              color: active ? AppColors.accent : AppColors.textSecondary),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              color: active ? AppColors.accent : AppColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolbarButton extends StatelessWidget {
  const _ToolbarButton({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: _Pill(icon: icon, label: label, active: active),
      ),
    );
  }
}

class _SelectedChip extends StatelessWidget {
  const _SelectedChip({required this.label, required this.onDeleted});

  final String label;
  final VoidCallback onDeleted;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.only(left: 10),
      decoration: BoxDecoration(
        color: AppColors.accent.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.accent.withValues(alpha: 0.55)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 180),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: AppColors.accent,
              ),
            ),
          ),
          InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: onDeleted,
            child: const Padding(
              padding: EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child:
                  Icon(Icons.close_rounded, size: 14, color: AppColors.accent),
            ),
          ),
        ],
      ),
    );
  }
}

class _TrackTile extends StatelessWidget {
  const _TrackTile({
    required this.track,
    required this.index,
    required this.isCurrent,
    required this.isPlaying,
    required this.isFavorite,
    required this.selecting,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onToggleFavorite,
    required this.onEditTags,
    required this.onStartSelect,
  });

  final Track track;
  final int index;
  final bool isCurrent;
  final bool isPlaying;
  final bool isFavorite;
  final bool selecting;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onToggleFavorite;
  final VoidCallback onEditTags;
  final VoidCallback onStartSelect;

  @override
  Widget build(BuildContext context) {
    final labels = <String>{
      if (track.category.isNotEmpty) track.category,
      if (track.lang.isNotEmpty) track.lang,
      ...track.userTags.map((e) => '#$e'),
      ...track.tags.where((e) => !track.userTags.contains(e)).map((e) => '#$e'),
    }.toList();
    final meta = [
      track.displayArtist,
      if (track.album.isNotEmpty) track.album,
    ].join(' · ');
    final bgColor = selecting && selected
        ? AppColors.accent.withValues(alpha: 0.16)
        : isCurrent
            ? AppColors.accent.withValues(alpha: 0.14)
            : Colors.transparent;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Material(
        color: bgColor,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          onLongPress: selecting ? null : onLongPress,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                if (selecting)
                  Container(
                    width: 40,
                    height: 40,
                    alignment: Alignment.center,
                    child: Container(
                      width: 22,
                      height: 22,
                      decoration: BoxDecoration(
                        color: selected ? AppColors.accent : Colors.transparent,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: selected ? AppColors.accent : AppColors.border,
                          width: 1.5,
                        ),
                      ),
                      child: selected
                          ? const Icon(Icons.check_rounded,
                              size: 16, color: Colors.white)
                          : null,
                    ),
                  )
                else
                  Container(
                    width: 40,
                    height: 40,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: isCurrent
                          ? AppColors.accent.withValues(alpha: 0.25)
                          : AppColors.surfaceHigh,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: isPlaying
                        ? const Icon(
                            Icons.equalizer_rounded,
                            color: AppColors.accent,
                            size: 20,
                          )
                        : Text(
                            '${index + 1}',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: isCurrent
                                  ? AppColors.accent
                                  : AppColors.textSecondary,
                            ),
                          ),
                  ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        track.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight:
                              isCurrent ? FontWeight.w700 : FontWeight.w500,
                          color: isCurrent
                              ? AppColors.accent
                              : AppColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        meta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppColors.textSecondary,
                        ),
                      ),
                      if (labels.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Wrap(
                          spacing: 4,
                          runSpacing: 2,
                          children: [
                            for (final label in labels.take(4))
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: AppColors.surfaceHigh,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  label,
                                  style: const TextStyle(
                                    fontSize: 9.5,
                                    color: AppColors.textSecondary,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                _FormatBadge(ext: track.ext),
                if (!selecting) ...[
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 34, minHeight: 34),
                    padding: EdgeInsets.zero,
                    tooltip: isFavorite ? '取消收藏' : '收藏',
                    onPressed: onToggleFavorite,
                    icon: Icon(
                      isFavorite
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      size: 19,
                      color: isFavorite
                          ? AppColors.danger
                          : AppColors.textSecondary,
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '更多',
                    padding: EdgeInsets.zero,
                    color: AppColors.surfaceHigh,
                    icon: const Icon(
                      Icons.more_vert_rounded,
                      size: 18,
                      color: AppColors.textSecondary,
                    ),
                    onSelected: (value) {
                      if (value == 'tag') {
                        onEditTags();
                      } else if (value == 'select') {
                        onStartSelect();
                      }
                    },
                    itemBuilder: (context) => const [
                      PopupMenuItem<String>(
                        value: 'tag',
                        height: 38,
                        child: Row(
                          children: [
                            Icon(Icons.sell_outlined,
                                size: 16, color: AppColors.textSecondary),
                            SizedBox(width: 8),
                            Text('编辑标签', style: TextStyle(fontSize: 13)),
                          ],
                        ),
                      ),
                      PopupMenuItem<String>(
                        value: 'select',
                        height: 38,
                        child: Row(
                          children: [
                            Icon(Icons.checklist_rounded,
                                size: 17, color: AppColors.textSecondary),
                            SizedBox(width: 8),
                            Text('多选', style: TextStyle(fontSize: 13)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ScrollTopSegment extends StatelessWidget {
  const _ScrollTopSegment({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.color = AppColors.textPrimary,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        label: tooltip,
        excludeSemantics: true,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 17, color: color),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FormatBadge extends StatelessWidget {
  const _FormatBadge({required this.ext});

  final String ext;

  @override
  Widget build(BuildContext context) {
    final lower = ext.toLowerCase();
    Color color;
    switch (lower) {
      case 'flac':
      case 'wav':
        color = AppColors.accent2;
        break;
      case 'mp3':
        color = AppColors.accent;
        break;
      case 'm4a':
      case 'aac':
      case 'ogg':
        color = AppColors.warning;
        break;
      default:
        color = AppColors.textSecondary;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(
        lower.isEmpty ? '?' : lower.toUpperCase(),
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w700,
          color: color,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}
