import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import '../services/app_controller.dart';
import '../services/daily_prefetch.dart';
import '../services/daily_recommend.dart';
import '../services/player_controller.dart';
import 'player_bar.dart';
import 'theme.dart';

/// 每日推荐全屏页：按听歌风格生成当天 30 首，支持当天缓存命中免闪动与 stale 降级展示。
class DailyRecommendPage extends StatefulWidget {
  const DailyRecommendPage({
    super.key,
    required this.controller,
    this.loader,
    this.onPlay,
  });

  final AppController controller;

  /// 注入用：返回 DailyRecommendState；默认走真实 service。
  final Future<DailyRecommendState> Function()? loader;

  /// 注入用：(tracks, index)；默认 controller.player?.playFrom(tracks, index, source: daily:date)。
  final Future<void> Function(List<Track> tracks, int index)? onPlay;

  @override
  State<DailyRecommendPage> createState() => _DailyRecommendPageState();
}

class _DailyRecommendPageState extends State<DailyRecommendPage>
    with WidgetsBindingObserver {
  Timer? _midnight;
  String _day = dailyDateKey(dailyBeijingNow());

  void _checkDay() {
    final now = dailyBeijingNow();
    final tomorrow = DateTime.utc(now.year, now.month, now.day + 1);
    _midnight?.cancel();
    _midnight = Timer(tomorrow.difference(now), _checkDay);
    if (_day != dailyDateKey(now) && !_loading) {
      _day = dailyDateKey(now);
      _load();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _checkDay();
  }

  @override
  void dispose() {
    _midnight?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  DailyRecommendService? _service;
  bool _loading = false;
  String? _error;
  DailyRecommendState? _state;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkDay();
    if (widget.loader != null) {
      _load();
      return;
    }
    final prefs = widget.controller.prefs;
    if (prefs != null) {
      _service = createDailyRecommendService(widget.controller, prefs: prefs);
      _state = _service!.peekToday();
      if (_state == null) _load();
      return;
    }
    _load();
  }

  /// 真实模式加载：首次（controller.prefs 为 null 的异常/测试场景）懒创建 service，
  /// 同页重试复用同一个 `_service`。
  Future<DailyRecommendState> _serviceLoader() async {
    var service = _service;
    if (service == null) {
      final prefs =
          widget.controller.prefs ?? await SharedPreferences.getInstance();
      service = createDailyRecommendService(widget.controller, prefs: prefs);
      _service = service;
    }
    return service.load();
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final state = await (widget.loader ?? _serviceLoader)();
      if (!mounted) return;
      setState(() {
        _state = state;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    } finally {
      if (mounted && _day != dailyDateKey(dailyBeijingNow())) _checkDay();
    }
  }

  Future<void> _play(int index) async {
    final tracks = _state?.tracks ?? const <Track>[];
    if (tracks.isEmpty) return;
    final onPlay = widget.onPlay;
    if (onPlay != null) {
      await onPlay(tracks, index);
    } else {
      final date = _state?.date ?? dailyDateKey(DateTime.now());
      await widget.controller.player
          ?.playFrom(tracks, index, source: dailyQueueSource(date));
    }
  }

  String _monthDay(String date) =>
      date.length >= 10 ? date.substring(5) : date;

  @override
  Widget build(BuildContext context) {
    final player = widget.controller.player;
    final state = _state;
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFF0E1018), Color(0xFF0B0D12)],
          ),
        ),
        child: SafeArea(
          child: Column(
            children: [
              _buildHeader(context, state),
              if (state?.stale == true) _buildStaleBanner(state!),
              Expanded(child: _buildBody(player)),
              if (player != null)
                PlayerBar(
                  player: player,
                  lyrics: widget.controller.lyrics,
                  controller: widget.controller,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context, DailyRecommendState? state) {
    final String subtitle;
    if (state == null) {
      subtitle = '根据你的听歌风格 · 每日 30 首';
    } else if (state.coldStart) {
      subtitle = '${state.date} · 听歌记录还少，先随机推荐，多听会越来越准';
    } else {
      subtitle = '${state.date} · 根据你的听歌风格生成';
    }
    final canPlayAll =
        state != null && state.tracks.isNotEmpty && !_loading && _error == null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 4, 6, 2),
      child: Row(
        children: [
          IconButton(
            tooltip: '返回',
            onPressed: () => Navigator.of(context).maybePop(),
            icon: const Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 30,
              color: AppColors.textPrimary,
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  '每日推荐',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          TextButton.icon(
            key: const ValueKey('daily-recommend-play-all'),
            onPressed: canPlayAll ? () => _play(0) : null,
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: const Text('播放全部'),
          ),
        ],
      ),
    );
  }

  Widget _buildStaleBanner(DailyRecommendState state) {
    return Container(
      key: const ValueKey('daily-recommend-stale-banner'),
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.warning.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.warning.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.warning_amber_rounded,
            size: 16,
            color: AppColors.warning,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '今日更新失败，展示 ${_monthDay(state.date)} 的推荐',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.warning,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(PlayerController? player) {
    if (_loading) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: AppColors.accent),
            SizedBox(height: 10),
            Text(
              '正在为你挑选今天的 30 首…',
              style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
            ),
          ],
        ),
      );
    }
    final state = _state;
    if (_error != null && state == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.error_outline_rounded,
                size: 48,
                color: AppColors.textSecondary,
              ),
              const SizedBox(height: 12),
              const Text(
                '加载失败',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _error!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 16),
              FilledButton(
                key: const ValueKey('daily-recommend-retry'),
                onPressed: _load,
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (state == null || state.tracks.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.music_off_rounded,
                size: 48,
                color: AppColors.textSecondary,
              ),
              SizedBox(height: 12),
              Text(
                '曲库里还没有可推荐的歌曲',
                style: TextStyle(fontSize: 14, color: AppColors.textSecondary),
              ),
            ],
          ),
        ),
      );
    }
    final tracks = state.tracks;
    return AnimatedBuilder(
      animation: Listenable.merge([if (player != null) player]),
      builder: (context, _) => ListView.builder(
        padding: const EdgeInsets.fromLTRB(12, 2, 12, 16),
        itemCount: tracks.length,
        itemBuilder: (context, index) {
          final track = tracks[index];
          final isCurrent = player?.current?.id == track.id;
          return _DailyRecommendTile(
            key: ValueKey('daily-recommend-item-$index'),
            track: track,
            index: index,
            isCurrent: isCurrent,
            isPlaying: isCurrent && (player?.playing ?? false),
            onTap: () => _play(index),
          );
        },
      ),
    );
  }
}

class _DailyRecommendTile extends StatelessWidget {
  const _DailyRecommendTile({
    super.key,
    required this.track,
    required this.index,
    required this.isCurrent,
    required this.isPlaying,
    required this.onTap,
  });

  final Track track;
  final int index;
  final bool isCurrent;
  final bool isPlaying;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final subtitle = track.album.isNotEmpty
        ? '${track.displayArtist} · ${track.album}'
        : track.displayArtist;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Material(
        color: isCurrent
            ? AppColors.accent.withValues(alpha: 0.14)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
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
                        subtitle,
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
              ],
            ),
          ),
        ),
      ),
    );
  }
}
