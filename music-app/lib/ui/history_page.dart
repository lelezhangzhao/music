import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/app_controller.dart';
import '../services/playback_history.dart';
import 'player_bar.dart';
import 'theme.dart';

/// 全屏播放记录页：最近播放的曲目按时间倒序展示，最多 100 条。
class PlaybackHistoryPage extends StatelessWidget {
  const PlaybackHistoryPage({super.key, required this.controller});

  final AppController controller;

  Future<void> _confirmClear(
    BuildContext context,
    PlaybackHistory history,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text(
          '清空播放记录',
          style: TextStyle(color: AppColors.textPrimary),
        ),
        content: const Text(
          '确定清空全部播放记录吗？此操作不可恢复。',
          style: TextStyle(color: AppColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed == true) history.clear();
  }

  @override
  Widget build(BuildContext context) {
    final history = controller.playbackHistory;
    final player = controller.player;
    if (history == null || player == null) {
      return const Scaffold(body: SizedBox.shrink());
    }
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
          child: AnimatedBuilder(
            animation: history,
            builder: (context, _) {
              final entries = history.entries;
              final tracks =
                  entries.map((e) => e.track).toList(growable: false);
              return Column(
                children: [
                  _buildHeader(context, history, entries.length),
                  Expanded(
                    child: entries.isEmpty
                        ? _buildEmpty()
                        : AnimatedBuilder(
                            animation: player,
                            builder: (context, _) => ListView.builder(
                              padding:
                                  const EdgeInsets.fromLTRB(12, 2, 12, 16),
                              itemCount: entries.length,
                              itemBuilder: (context, index) {
                                final entry = entries[index];
                                final isCurrent =
                                    player.current?.id == entry.track.id;
                                return _HistoryTile(
                                  entry: entry,
                                  index: index,
                                  isCurrent: isCurrent,
                                  isPlaying: isCurrent && player.playing,
                                  onTap: () =>
                                      player.playFrom(tracks, index),
                                );
                              },
                            ),
                          ),
                  ),
                  PlayerBar(
                    player: player,
                    lyrics: controller.lyrics,
                    controller: controller,
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(
    BuildContext context,
    PlaybackHistory history,
    int count,
  ) {
    final canClear = count > 0;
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
                  '播放记录',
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
                  count == 0
                      ? '暂无播放记录'
                      : '最近 $count 条 · 最多 ${PlaybackHistory.maxEntries} 条',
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
          IconButton(
            tooltip: '清空播放记录',
            onPressed: canClear
                ? () => unawaited(_confirmClear(context, history))
                : null,
            icon: Icon(
              Icons.delete_sweep_rounded,
              size: 22,
              color: canClear
                  ? AppColors.danger
                  : AppColors.textSecondary.withValues(alpha: 0.4),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty() {
    return const Center(
      child: Padding(
        padding: EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.history_toggle_off_rounded,
              size: 48,
              color: AppColors.textSecondary,
            ),
            SizedBox(height: 12),
            Text(
              '还没有播放记录',
              style: TextStyle(
                fontSize: 14,
                color: AppColors.textSecondary,
              ),
            ),
            SizedBox(height: 6),
            Text(
              '播放歌曲后会自动记录在这里，最多保留 100 条',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HistoryTile extends StatelessWidget {
  const _HistoryTile({
    required this.entry,
    required this.index,
    required this.isCurrent,
    required this.isPlaying,
    required this.onTap,
  });

  final PlaybackHistoryEntry entry;
  final int index;
  final bool isCurrent;
  final bool isPlaying;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final track = entry.track;
    final meta = [
      track.displayArtist,
      if (track.ext.isNotEmpty) track.ext.toUpperCase(),
    ].join(' · ');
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
                        meta,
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
                const SizedBox(width: 8),
                Text(
                  formatPlayedAt(entry.playedAt),
                  style: const TextStyle(
                    fontSize: 11,
                    color: AppColors.textSecondary,
                    fontFeatures: [FontFeature.tabularFigures()],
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

/// 播放时间格式化：今天 / 昨天显示时间，同年显示月日，跨年显示完整日期。
String formatPlayedAt(DateTime time, {DateTime? now}) {
  final current = now ?? DateTime.now();
  final today = DateTime.utc(current.year, current.month, current.day);
  final day = DateTime.utc(time.year, time.month, time.day);
  final diffDays = today.difference(day).inDays;
  String two(int v) => v.toString().padLeft(2, '0');
  final hm = '${two(time.hour)}:${two(time.minute)}';
  if (diffDays == 0) return '今天 $hm';
  if (diffDays == 1) return '昨天 $hm';
  if (time.year == current.year) {
    return '${two(time.month)}-${two(time.day)} $hm';
  }
  return '${time.year}-${two(time.month)}-${two(time.day)} $hm';
}
