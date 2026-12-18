import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../lyrics/lyrics_repository.dart';
import '../models/models.dart';
import '../services/app_controller.dart';
import '../services/lyrics_controller.dart';
import '../services/play_queue.dart';
import '../services/player_controller.dart';
import 'lyrics_page.dart';
import 'theme.dart';
import 'volume_sheet.dart';

class PlayerBar extends StatefulWidget {
  const PlayerBar({
    super.key,
    required this.player,
    this.lyrics,
    this.controller,
  });

  final PlayerController player;

  /// 传入后点击播放条左侧信息区可进入全屏歌词页；避免在歌词页内部递归嵌套时为 null。
  final LyricsController? lyrics;

  /// 传入后当前播放曲目旁显示收藏图标，支持一键收藏/取消收藏。
  final AppController? controller;

  @override
  State<PlayerBar> createState() => _PlayerBarState();
}

/// 当前播放曲目的收藏按钮：监听 AppController 刷新状态，点击切换收藏并持久化。
class FavoriteIconButton extends StatelessWidget {
  const FavoriteIconButton({
    super.key,
    required this.controller,
    required this.track,
    this.iconSize = 21,
    this.inactiveColor = AppColors.textSecondary,
    this.compact = false,
  });

  final AppController controller;
  final Track track;
  final double iconSize;
  final Color inactiveColor;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final favorite = controller.isFavorite(track.id);
        return IconButton(
          tooltip: favorite ? '取消收藏' : '收藏',
          onPressed: () => unawaited(controller.toggleFavorite(track)),
          padding: compact ? EdgeInsets.zero : null,
          constraints: compact
              ? const BoxConstraints(minWidth: 34, minHeight: 38)
              : null,
          icon: Icon(
            favorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
            size: iconSize,
            color: favorite ? AppColors.danger : inactiveColor,
          ),
        );
      },
    );
  }
}

class _PlayerBarState extends State<PlayerBar> {
  String _structuralKey = '';

  @override
  void initState() {
    super.initState();
    _structuralKey = _keyOf(widget.player);
    widget.player.addListener(_onPlayerChanged);
  }

  @override
  void didUpdateWidget(covariant PlayerBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_onPlayerChanged);
      _structuralKey = _keyOf(widget.player);
      widget.player.addListener(_onPlayerChanged);
    }
  }

  @override
  void dispose() {
    widget.player.removeListener(_onPlayerChanged);
    super.dispose();
  }

  /// 只在曲目/播放态/模式等结构性字段变化时重建整条播放栏；
  /// 播放进度（约 5Hz）由 [_PlayerProgress] 单独监听并局部重建。
  static String _keyOf(PlayerController p) {
    final track = p.current;
    return <Object?>[
      track?.id,
      track?.title,
      track?.artist,
      p.playing,
      p.loading,
      p.volumePercent,
      p.mode.name,
      p.error,
      p.duration.inMilliseconds,
      p.queueLength,
      p.queueIndex,
    ].join('|');
  }

  void _onPlayerChanged() {
    final next = _keyOf(widget.player);
    if (next == _structuralKey) return;
    _structuralKey = next;
    if (mounted) setState(() {});
  }

  Future<void> _openLyrics() async {
    final lyrics = widget.lyrics;
    if (lyrics == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LyricsPage(
          player: widget.player,
          lyrics: lyrics,
          controller: widget.controller,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final track = player.current;
    if (track == null) return const SizedBox.shrink();
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border(
          top: BorderSide(color: AppColors.accent.withValues(alpha: 0.25)),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.4),
            blurRadius: 18,
            offset: const Offset(0, -6),
          ),
        ],
      ),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 信息区独占一行：封面 + 歌名/歌手/当前歌词 + 收藏，避免被右侧控制按钮挤没。
          Row(
            children: [
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: widget.lyrics == null ? null : _openLyrics,
                  child: Row(
                    children: [
                      Container(
                        width: 46,
                        height: 46,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(12),
                          gradient: LinearGradient(
                            colors: [
                              AppColors.accent.withValues(alpha: 0.95),
                              AppColors.accent2.withValues(alpha: 0.75),
                            ],
                          ),
                        ),
                        child: const Icon(
                          Icons.music_note_rounded,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    track.displayTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 15,
                                      height: 1.2,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.textPrimary,
                                    ),
                                  ),
                                ),
                                if (widget.lyrics != null) ...[
                                  const SizedBox(width: 5),
                                  const Icon(
                                    Icons.lyrics_rounded,
                                    size: 14,
                                    color: AppColors.accent2,
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 1),
                            Text(
                              player.loading
                                  ? '正在通过 P2P 隧道加载…'
                                  : '${track.displayArtist} · ${track.ext.toUpperCase()}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                height: 1.25,
                                color: AppColors.textSecondary,
                              ),
                            ),
                            if (widget.lyrics != null) ...[
                              const SizedBox(height: 2),
                              _PlayerLyricLine(
                                player: player,
                                lyrics: widget.lyrics!,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (widget.controller != null)
                FavoriteIconButton(
                  controller: widget.controller!,
                  track: track,
                  compact: true,
                ),
            ],
          ),
          const SizedBox(height: 2),
          _PlayerProgress(player: player),
          // 控制区单独一行：左侧模式/音量，中间上一首/播放/下一首，右侧播放列表进度。
          Row(
            children: [
              IconButton(
                tooltip: '播放模式：${player.mode.label}',
                onPressed: () {
                  player.cycleMode();
                  ScaffoldMessenger.of(context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(
                      SnackBar(
                        content: Text(
                          '已切换：${player.mode.label}（${player.mode.hint}）',
                        ),
                        duration: const Duration(milliseconds: 1600),
                      ),
                    );
                },
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 38, minHeight: 40),
                icon: Icon(
                  _modeIcon(player.mode),
                  size: 22,
                  color: player.mode == PlaybackMode.sequential
                      ? AppColors.textSecondary
                      : AppColors.accent2,
                ),
              ),
              IconButton(
                tooltip: '音量 ${player.volumePercent}%',
                onPressed: () => showVolumeSheet(context, player: player),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 38, minHeight: 40),
                icon: Icon(
                  _volumeIcon(player.volumePercent),
                  size: 20,
                  color: AppColors.textSecondary,
                ),
              ),
              Expanded(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      tooltip: '上一首',
                      onPressed: player.previous,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 42,
                        minHeight: 42,
                      ),
                      icon: const Icon(
                        Icons.skip_previous_rounded,
                        size: 28,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    Container(
                      decoration: const BoxDecoration(
                        color: AppColors.accent,
                        shape: BoxShape.circle,
                      ),
                      child: player.loading
                          ? const Padding(
                              padding: EdgeInsets.all(13),
                              child: SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              ),
                            )
                          : IconButton(
                              tooltip: player.playing ? '暂停' : '播放',
                              onPressed: player.toggle,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 44,
                                minHeight: 44,
                              ),
                              icon: Icon(
                                player.playing
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                size: 28,
                                color: Colors.white,
                              ),
                            ),
                    ),
                    IconButton(
                      tooltip: '下一首',
                      onPressed: player.next,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 42,
                        minHeight: 42,
                      ),
                      icon: const Icon(
                        Icons.skip_next_rounded,
                        size: 28,
                        color: AppColors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(
                width: 86,
                child: player.queueLength > 1
                    ? FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          '播放列表 ${player.queueIndex + 1} / ${player.queueLength}',
                          maxLines: 1,
                          style: const TextStyle(
                            fontSize: 11,
                            color: AppColors.textSecondary,
                          ),
                        ),
                      )
                    : null,
              ),
            ],
          ),
          if (player.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                children: [
                  const Icon(
                    Icons.error_outline_rounded,
                    size: 14,
                    color: AppColors.danger,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      player.error!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppColors.danger,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: player.retryCurrent,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 播放栏里的当前歌词行：同时监听播放器与歌词状态，仅在显示文本变化时刷新。
class _PlayerLyricLine extends StatefulWidget {
  const _PlayerLyricLine({required this.player, required this.lyrics});

  final PlayerController player;
  final LyricsController lyrics;

  @override
  State<_PlayerLyricLine> createState() => _PlayerLyricLineState();
}

class _PlayerLyricLineState extends State<_PlayerLyricLine> {
  String _text = '';
  bool _active = false;

  @override
  void initState() {
    super.initState();
    widget.player.addListener(_onChanged);
    widget.lyrics.addListener(_onChanged);
    final initial = _resolve();
    _text = initial.text;
    _active = initial.active;
  }

  @override
  void didUpdateWidget(covariant _PlayerLyricLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_onChanged);
      widget.player.addListener(_onChanged);
    }
    if (oldWidget.lyrics != widget.lyrics) {
      oldWidget.lyrics.removeListener(_onChanged);
      widget.lyrics.addListener(_onChanged);
    }
    _onChanged();
  }

  @override
  void dispose() {
    widget.player.removeListener(_onChanged);
    widget.lyrics.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    final next = _resolve();
    if (next.text == _text && next.active == _active) return;
    if (!mounted) return;
    setState(() {
      _text = next.text;
      _active = next.active;
    });
  }

  ({String text, bool active}) _resolve() {
    final lyrics = widget.lyrics;
    switch (lyrics.status) {
      case LyricsStatus.idle:
      case LyricsStatus.loading:
        return (text: '正在匹配歌词…', active: false);
      case LyricsStatus.error:
        return (text: '歌词加载失败', active: false);
      case LyricsStatus.instrumental:
        return (text: '纯音乐，请欣赏', active: false);
      case LyricsStatus.notFound:
        return (text: '暂无歌词', active: false);
      case LyricsStatus.found:
        final doc = lyrics.document;
        if (doc == null || doc.isEmpty) {
          return (text: '暂无歌词', active: false);
        }
        if (doc.synced) {
          final current = lyrics.lineTextAt(widget.player.position);
          if (current != null) return (text: current, active: true);
          // 前奏阶段：用第一句非空歌词作预览，避免歌词区域一直空白。
          for (final line in doc.lines) {
            final text = line.text.trim();
            if (text.isNotEmpty) return (text: text, active: false);
          }
          return (text: '暂无歌词', active: false);
        }
        for (final line in doc.lines) {
          final text = line.text.trim();
          if (text.isNotEmpty) return (text: text, active: false);
        }
        return (text: '暂无歌词', active: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Text(
      _text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 12.5,
        height: 1.25,
        fontWeight: _active ? FontWeight.w500 : FontWeight.w400,
        color: _active
            ? AppColors.accent2
            : AppColors.textSecondary.withValues(alpha: 0.9),
      ),
    );
  }
}

/// 进度条区域单独监听播放器（约 5Hz），避免整条播放栏随播放位置反复重建。
class _PlayerProgress extends StatefulWidget {
  const _PlayerProgress({required this.player});

  final PlayerController player;

  @override
  State<_PlayerProgress> createState() => _PlayerProgressState();
}

class _PlayerProgressState extends State<_PlayerProgress> {
  double? _dragValue;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.player,
      builder: (context, _) {
        final player = widget.player;
        final durationMs = player.duration.inMilliseconds;
        final maxMs = durationMs > 0 ? durationMs.toDouble() : 1.0;
        final positionMs = _dragValue ??
            player.position.inMilliseconds.toDouble().clamp(0.0, maxMs);
        return Row(
          children: [
            Text(
              _formatDuration(player.position),
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.textSecondary,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            Expanded(
              child: Slider(
                value: positionMs.clamp(0.0, maxMs),
                max: maxMs,
                onChanged: durationMs > 0
                    ? (value) => setState(() => _dragValue = value)
                    : null,
                onChangeEnd: durationMs > 0
                    ? (value) {
                        setState(() => _dragValue = null);
                        player.seek(Duration(milliseconds: value.round()));
                      }
                    : null,
              ),
            ),
            Text(
              durationMs > 0 ? _formatDuration(player.duration) : '--:--',
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.textSecondary,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ],
        );
      },
    );
  }
}

String _formatDuration(Duration duration) {
  var totalSeconds = duration.inSeconds;
  if (totalSeconds < 0) totalSeconds = 0;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:${two(minutes)}:${two(seconds)}';
  }
  return '${two(minutes)}:${two(seconds)}';
}

IconData _volumeIcon(int percent) {
  if (percent <= 0) return Icons.volume_off_rounded;
  if (percent <= 50) return Icons.volume_down_rounded;
  return Icons.volume_up_rounded;
}

IconData _modeIcon(PlaybackMode mode) {
  switch (mode) {
    case PlaybackMode.sequential:
      return Icons.playlist_play_rounded;
    case PlaybackMode.shuffle:
      return Icons.shuffle_rounded;
    case PlaybackMode.loopOne:
      return Icons.repeat_one_rounded;
  }
}
