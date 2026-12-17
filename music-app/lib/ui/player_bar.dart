import 'package:flutter/material.dart';

import '../services/lyrics_controller.dart';
import '../services/play_queue.dart';
import '../services/player_controller.dart';
import 'lyrics_page.dart';
import 'theme.dart';

class PlayerBar extends StatefulWidget {
  const PlayerBar({super.key, required this.player, this.lyrics});

  final PlayerController player;

  /// 传入后点击播放条左侧信息区可进入全屏歌词页；避免在歌词页内部递归嵌套时为 null。
  final LyricsController? lyrics;

  @override
  State<PlayerBar> createState() => _PlayerBarState();
}

class _PlayerBarState extends State<PlayerBar> {
  double? _dragValue;

  Future<void> _openLyrics() async {
    final lyrics = widget.lyrics;
    if (lyrics == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LyricsPage(player: widget.player, lyrics: lyrics),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    return AnimatedBuilder(
      animation: player,
      builder: (context, _) {
        final track = player.current;
        if (track == null) return const SizedBox.shrink();
        final durationMs = player.duration.inMilliseconds;
        final maxMs = durationMs > 0 ? durationMs.toDouble() : 1.0;
        final positionMs =
            _dragValue ?? player.position.inMilliseconds.toDouble().clamp(0.0, maxMs);
        return Container(
          decoration: BoxDecoration(
            color: AppColors.surface,
            border: Border(
              top: BorderSide(color: AppColors.accent.withOpacity(0.25)),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.4),
                blurRadius: 18,
                offset: const Offset(0, -6),
              ),
            ],
          ),
          padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: widget.lyrics == null ? null : _openLyrics,
                      child: Row(
                        children: [
                          Container(
                            width: 42,
                            height: 42,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(12),
                              gradient: LinearGradient(
                                colors: [
                                  AppColors.accent.withOpacity(0.95),
                                  AppColors.accent2.withOpacity(0.75),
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
                                const SizedBox(height: 2),
                                Text(
                                  player.loading
                                      ? '正在通过 P2P 隧道加载…'
                                      : '${track.displayArtist} · ${track.ext.toUpperCase()}',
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
                    constraints: const BoxConstraints(minWidth: 34, minHeight: 38),
                    icon: Icon(
                      _modeIcon(player.mode),
                      size: 22,
                      color: player.mode == PlaybackMode.sequential
                          ? AppColors.textSecondary
                          : AppColors.accent2,
                    ),
                  ),
                  IconButton(
                    tooltip: player.muted ? '取消静音' : '静音',
                    onPressed: player.toggleMute,
                    icon: Icon(
                      player.muted
                          ? Icons.volume_off_rounded
                          : Icons.volume_up_rounded,
                      size: 20,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  IconButton(
                    tooltip: '上一首',
                    onPressed: player.previous,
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
                    icon: const Icon(
                      Icons.skip_next_rounded,
                      size: 28,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Row(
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
              if (player.queue.length > 1)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '播放列表 ${player.queueIndex + 1} / ${player.queue.length}',
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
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
