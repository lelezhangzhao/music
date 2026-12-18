import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;

import '../lyrics/lrc.dart';
import '../lyrics/lyrics_repository.dart';
import '../services/app_controller.dart';
import '../services/lyrics_controller.dart';
import '../services/player_controller.dart';
import 'player_bar.dart';
import 'theme.dart';

/// 全屏歌词页：当前句高亮、点行跳转、手动滚动后显示「回到当前」。
class LyricsPage extends StatefulWidget {
  const LyricsPage({
    super.key,
    required this.player,
    required this.lyrics,
    this.controller,
  });

  final PlayerController player;
  final LyricsController lyrics;

  /// 传入后在标题栏显示当前播放曲目的收藏图标。
  final AppController? controller;

  @override
  State<LyricsPage> createState() => _LyricsPageState();
}

class _LyricsPageState extends State<LyricsPage> {
  final ScrollController _scroll = ScrollController();
  List<GlobalKey> _lineKeys = const [];
  String? _lineKeysTrackId;
  int _currentIndex = -1;
  int _lastAutoIndex = -2;
  bool _follow = true;
  bool _showBackToCurrent = false;
  bool _autoScrolling = false;

  @override
  void initState() {
    super.initState();
    widget.player.addListener(_onPlayerTick);
    widget.lyrics.addListener(_onLyricsChanged);
    _rebuildLineKeys();
    _currentIndex = widget.lyrics.indexAt(widget.player.position);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final index = widget.lyrics.indexAt(widget.player.position);
      _lastAutoIndex = index;
      _scrollToIndex(index >= 0 ? index : 0, animate: false);
    });
  }

  @override
  void dispose() {
    widget.player.removeListener(_onPlayerTick);
    widget.lyrics.removeListener(_onLyricsChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _rebuildLineKeys() {
    final trackId = widget.player.current?.id ?? widget.lyrics.track?.id;
    final doc = widget.lyrics.document;
    if (trackId != _lineKeysTrackId) {
      _follow = true;
      _showBackToCurrent = false;
      _lastAutoIndex = -2;
    }
    _lineKeysTrackId = trackId;
    _lineKeys = List<GlobalKey>.generate(
      doc?.lines.length ?? 0,
      (_) => GlobalKey(),
      growable: false,
    );
  }

  void _onLyricsChanged() {
    if (!mounted) return;
    _rebuildLineKeys();
    _currentIndex = widget.lyrics.indexAt(widget.player.position);
    setState(() {});
    if (widget.lyrics.status == LyricsStatus.found &&
        widget.lyrics.document != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final index = widget.lyrics.indexAt(widget.player.position);
        _lastAutoIndex = index;
        _scrollToIndex(index >= 0 ? index : 0, animate: false);
      });
    }
  }

  void _onPlayerTick() {
    final doc = widget.lyrics.document;
    if (widget.lyrics.status != LyricsStatus.found ||
        doc == null ||
        !doc.synced) {
      return;
    }
    final index = widget.lyrics.indexAt(widget.player.position);
    if (index != _currentIndex) {
      setState(() => _currentIndex = index);
    }
    if (index == _lastAutoIndex) return;
    _lastAutoIndex = index;
    if (!_follow) return;
    _scrollToIndex(index >= 0 ? index : 0, animate: index >= 0);
  }

  void _scrollToIndex(int index, {bool animate = true}) {
    if (index < 0 || index >= _lineKeys.length) return;
    final lineContext = _lineKeys[index].currentContext;
    if (lineContext == null) return;
    final future = Scrollable.ensureVisible(
      lineContext,
      alignment: 0.42,
      duration: animate ? const Duration(milliseconds: 380) : Duration.zero,
      curve: Curves.easeOutCubic,
    );
    if (animate) {
      _autoScrolling = true;
      unawaited(future.whenComplete(() {
        _autoScrolling = false;
      }));
    }
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _pauseFollow();
    } else if (notification is ScrollUpdateNotification &&
        notification.dragDetails != null) {
      _pauseFollow();
    } else if (notification is UserScrollNotification &&
        notification.direction != ScrollDirection.idle &&
        !_autoScrolling) {
      _pauseFollow();
    }
    return false;
  }

  void _pauseFollow() {
    if (!mounted) return;
    if (!_follow && _showBackToCurrent) return;
    setState(() {
      _follow = false;
      _showBackToCurrent = true;
    });
  }

  void _backToCurrent() {
    final index = widget.lyrics.indexAt(widget.player.position);
    setState(() {
      _follow = true;
      _showBackToCurrent = false;
    });
    _scrollToIndex(index >= 0 ? index : 0, animate: true);
  }

  void _seekToLine(LyricLine line) {
    unawaited(widget.player.seek(line.time));
    if (!_follow || _showBackToCurrent) {
      setState(() {
        _follow = true;
        _showBackToCurrent = false;
      });
    }
  }

  Future<void> _showImportDialog() async {
    final controller = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导入歌词'),
        content: SizedBox(
          width: double.maxFinite,
          child: TextField(
            controller: controller,
            minLines: 6,
            maxLines: 10,
            style: const TextStyle(
              fontSize: 13.5,
              height: 1.4,
              color: AppColors.textPrimary,
            ),
            decoration: const InputDecoration(
              hintText: '粘贴 LRC（带 [mm:ss.xx] 时间轴）或纯文本歌词，保存后将覆盖自动匹配结果',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || text == null) return;
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('歌词内容为空')),
      );
      return;
    }
    try {
      await widget.lyrics.importManual(trimmed);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('歌词已导入')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('导入失败：$e')),
      );
    }
  }

  Future<void> _rematch() async {
    await widget.lyrics.rematch();
    if (!mounted) return;
    final failed = widget.lyrics.status == LyricsStatus.error;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          failed
              ? '重新匹配失败：${widget.lyrics.error ?? '请稍后重试'}'
              : '已重新匹配歌词',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final lyrics = widget.lyrics;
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
              _buildHeader(player),
              Expanded(child: _buildBody(player, lyrics)),
              PlayerBar(player: player),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(PlayerController player) {
    return AnimatedBuilder(
      animation: player,
      builder: (context, _) {
        final track = player.current;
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
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      track?.displayTitle ?? '歌词',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      track?.displayArtist ?? '',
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
              if (widget.controller != null && track != null)
                FavoriteIconButton(
                  controller: widget.controller!,
                  track: track,
                  iconSize: 23,
                ),
              PopupMenuButton<String>(
                tooltip: '歌词选项',
                icon: const Icon(
                  Icons.more_vert_rounded,
                  color: AppColors.textPrimary,
                ),
                onSelected: (value) {
                  if (value == 'import') {
                    unawaited(_showImportDialog());
                  } else if (value == 'rematch') {
                    unawaited(_rematch());
                  }
                },
                itemBuilder: (context) => const [
                  PopupMenuItem(
                    value: 'import',
                    child: Row(
                      children: [
                        Icon(Icons.edit_note_rounded, size: 18),
                        SizedBox(width: 8),
                        Text('导入歌词'),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'rematch',
                    child: Row(
                      children: [
                        Icon(Icons.refresh_rounded, size: 18),
                        SizedBox(width: 8),
                        Text('重新匹配'),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildBody(PlayerController player, LyricsController lyrics) {
    if (player.current == null) {
      return const _LyricsMessage(
        icon: Icons.music_note_rounded,
        title: '当前没有播放歌曲',
      );
    }
    switch (lyrics.status) {
      case LyricsStatus.idle:
      case LyricsStatus.loading:
        return const _LyricsMessage(
          loading: true,
          title: '正在匹配歌词…',
          subtitle: '由本地代理匹配曲库、内嵌歌词与 LRCLIB',
        );
      case LyricsStatus.error:
        return _LyricsMessage(
          icon: Icons.cloud_off_rounded,
          title: '歌词加载失败',
          subtitle: lyrics.error ?? '请检查网络后重试',
          actionLabel: '重试',
          onAction: () => unawaited(lyrics.retry()),
        );
      case LyricsStatus.notFound:
        return _LyricsMessage(
          icon: Icons.lyrics_outlined,
          title: '暂未找到这首歌的歌词',
          subtitle: '本地代理会继续自动匹配，也可右上角手动导入',
          actionLabel: '重试',
          onAction: () => unawaited(lyrics.retry()),
        );
      case LyricsStatus.instrumental:
        return const _LyricsMessage(
          icon: Icons.piano_rounded,
          title: '纯音乐，请欣赏',
        );
      case LyricsStatus.found:
        final doc = lyrics.document;
        if (doc == null || doc.isEmpty) {
          return const _LyricsMessage(
            icon: Icons.lyrics_outlined,
            title: '暂未找到这首歌的歌词',
          );
        }
        if (!doc.synced) return _buildStaticLyrics(doc);
        return _buildSyncedLyrics(doc, _currentIndex);
    }
  }

  Widget _buildSyncedLyrics(LyricsDocument doc, int currentIndex) {
    if (_lineKeys.length != doc.lines.length) {
      _rebuildLineKeys();
    }
    final verticalPadding = MediaQuery.of(context).size.height * 0.26;
    return Stack(
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: _onScrollNotification,
          child: SingleChildScrollView(
            controller: _scroll,
            physics: const BouncingScrollPhysics(
              parent: AlwaysScrollableScrollPhysics(),
            ),
            padding: EdgeInsets.fromLTRB(26, verticalPadding, 26, verticalPadding),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                for (var i = 0; i < doc.lines.length; i++)
                  _buildLyricLine(i, doc.lines[i], i == currentIndex),
              ],
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          top: 6,
          child: IgnorePointer(
            ignoring: !_showBackToCurrent,
            child: AnimatedOpacity(
              opacity: _showBackToCurrent ? 1 : 0,
              duration: const Duration(milliseconds: 180),
              child: Center(
                child: FilledButton.tonalIcon(
                  onPressed: _backToCurrent,
                  icon: const Icon(Icons.my_location_rounded, size: 16),
                  label: const Text('回到当前'),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.surfaceHigh,
                    foregroundColor: AppColors.accent2,
                    side: const BorderSide(color: AppColors.border),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildLyricLine(int index, LyricLine line, bool active) {
    return Padding(
      key: index < _lineKeys.length ? _lineKeys[index] : null,
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _seekToLine(line),
        child: Center(
          child: AnimatedDefaultTextStyle(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
            style: TextStyle(
              fontSize: active ? 19 : 15,
              height: 1.45,
              fontWeight: active ? FontWeight.w700 : FontWeight.w400,
              color: active
                  ? AppColors.textPrimary
                  : AppColors.textSecondary.withValues(alpha: 0.62),
            ),
            child: Text(line.text, textAlign: TextAlign.center),
          ),
        ),
      ),
    );
  }

  Widget _buildStaticLyrics(LyricsDocument doc) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 24, 28, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          for (final line in doc.lines)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Text(
                line.text,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 16,
                  height: 1.5,
                  color: AppColors.textPrimary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _LyricsMessage extends StatelessWidget {
  const _LyricsMessage({
    this.icon,
    this.loading = false,
    required this.title,
    this.subtitle,
    this.actionLabel,
    this.onAction,
  });

  final IconData? icon;
  final bool loading;
  final String title;
  final String? subtitle;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loading)
              const SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(
                  strokeWidth: 2.4,
                  color: AppColors.accent,
                ),
              )
            else
              Icon(icon ?? Icons.lyrics_outlined,
                  size: 46, color: AppColors.textSecondary),
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
              ),
            ),
            if (subtitle != null && subtitle!.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                subtitle!,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 18),
              OutlinedButton(
                onPressed: onAction,
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.accent2,
                  side: const BorderSide(color: AppColors.border),
                ),
                child: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
