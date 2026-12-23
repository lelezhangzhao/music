import 'package:material_ui/material_ui.dart';

import '../cache/audio_cache.dart';
import '../services/app_controller.dart';
import 'theme.dart';

const int _gb = 1024 * 1024 * 1024;

String _formatPlaylistTime(int millisecondsSinceEpoch) {
  final time =
      DateTime.fromMillisecondsSinceEpoch(millisecondsSinceEpoch).toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}

Future<void> showCacheSheet(
  BuildContext context, {
  required AppController controller,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => CacheSheet(controller: controller),
  );
}

/// 把字节数格式化为易读文本（B / KB / MB / GB / TB）。
String formatCacheBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  if (unit == 0) return '${value.toStringAsFixed(0)} B';
  final text =
      value >= 100 ? value.toStringAsFixed(0) : value.toStringAsFixed(1);
  final trimmed =
      text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
  return '$trimmed ${units[unit]}';
}

class CacheSheet extends StatefulWidget {
  const CacheSheet({super.key, required this.controller});

  final AppController controller;

  @override
  State<CacheSheet> createState() => _CacheSheetState();
}

class _CacheSheetState extends State<CacheSheet> with WidgetsBindingObserver {
  static const int _minGb = 1;
  static const int _maxGb = 200;
  static const List<int> _presets = [10, 20, 50, 100, 200];

  double _draftGb = 50;
  bool _userEditing = false;
  bool _applying = false;
  bool _exportingPlaylist = false;
  String? _playlistStatus;
  bool _playlistError = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从系统授权页返回后重新检测缓存目录（内部存储/Music/yue）。
    if (state == AppLifecycleState.resumed) {
      widget.controller.audioCache?.reloadLocation();
    }
  }

  Future<void> _applyLimit(int gb) async {
    final cache = widget.controller.audioCache;
    if (cache == null || _applying) return;
    setState(() {
      _applying = true;
      _userEditing = false;
      _draftGb = gb.toDouble().clamp(_minGb.toDouble(), _maxGb.toDouble());
    });
    try {
      await cache.setLimitBytes(gb * _gb);
    } finally {
      if (mounted) {
        setState(() => _applying = false);
      } else {
        _applying = false;
      }
    }
  }

  Future<void> _confirmClear(AudioCache cache) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        title:
            const Text('清空缓存', style: TextStyle(color: AppColors.textPrimary)),
        content: const Text(
          '将删除所有已缓存的歌曲文件，下次播放会重新缓存。确定继续吗？',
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
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await cache.clear();
  }

  Future<void> _exportPlaylist() async {
    if (_exportingPlaylist) return;
    setState(() {
      _exportingPlaylist = true;
      _playlistError = false;
      _playlistStatus = null;
    });
    try {
      final result = await widget.controller.exportPowerampPlaylist();
      if (!mounted) return;
      setState(() {
        _exportingPlaylist = false;
        _playlistStatus = '已导出 ${result.trackCount} 首：${result.path}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _exportingPlaylist = false;
        _playlistError = true;
        _playlistStatus = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cache = widget.controller.audioCache;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          border: Border.all(color: AppColors.border),
        ),
        child: SafeArea(
          top: false,
          child: cache == null
              ? const _UnsupportedView()
              : AnimatedBuilder(
                  animation: Listenable.merge([cache, widget.controller]),
                  builder: (context, _) => _buildBody(context, cache),
                ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context, AudioCache cache) {
    final stats = cache.stats;
    if (!stats.supported) return const _UnsupportedView();

    if (!_userEditing) {
      _draftGb = (stats.limitBytes / _gb)
          .clamp(_minGb.toDouble(), _maxGb.toDouble())
          .roundToDouble();
    }
    final used = stats.usedBytes;
    final limit = stats.limitBytes;
    final ratio = limit > 0 ? (used / limit).clamp(0.0, 1.0) : 0.0;
    final draftGb = _draftGb.round();

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Center(
            child: Container(
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: AppColors.border,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              const Text(
                '本地缓存',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textPrimary,
                ),
              ),
              const Spacer(),
              Text(
                '${stats.trackCount} 首已缓存',
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.surfaceHigh,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.sd_storage_rounded,
                        size: 18, color: AppColors.accent),
                    const SizedBox(width: 8),
                    Text(
                      '已用 ${formatCacheBytes(used)}',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '上限 ${formatCacheBytes(limit)}',
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '原文件 ${stats.origCount} 首 · 省流 128K ${stats.lowCount} 首',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: ratio,
                    minHeight: 6,
                    backgroundColor: AppColors.border,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      ratio > 0.9 ? AppColors.warning : AppColors.accent,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    const Text(
                      '省流 128K 独立配额',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.textSecondary,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '${formatCacheBytes(stats.lowBytes)} / '
                      '${formatCacheBytes(stats.lowLimitBytes)}',
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: stats.lowLimitBytes > 0
                        ? (stats.lowBytes / stats.lowLimitBytes).clamp(0.0, 1.0)
                        : 0.0,
                    minHeight: 4,
                    backgroundColor: AppColors.border,
                    valueColor:
                        const AlwaysStoppedAnimation<Color>(AppColors.success),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _buildLocationCard(stats, cache),
          const SizedBox(height: 12),
          _buildPowerampCard(stats),
          const SizedBox(height: 12),
          _buildNextPrefetchCard(),
          const SizedBox(height: 12),
          _buildBluetoothCard(),
          const SizedBox(height: 18),
          Row(
            children: [
              const Text(
                '最大缓存空间',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const Spacer(),
              Text(
                '$draftGb GB',
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: AppColors.accent2,
                ),
              ),
            ],
          ),
          Slider(
            value: _draftGb.clamp(_minGb.toDouble(), _maxGb.toDouble()),
            min: _minGb.toDouble(),
            max: _maxGb.toDouble(),
            divisions: _maxGb - _minGb,
            label: '$draftGb GB',
            onChanged: (v) {
              setState(() {
                _userEditing = true;
                _draftGb = v.roundToDouble();
              });
            },
            onChangeEnd: (v) => _applyLimit(v.round()),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final gb in _presets)
                _PresetChip(
                  label: '$gb GB',
                  selected: draftGb == gb,
                  onTap: () => _applyLimit(gb),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: AppColors.accent.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(12),
              border:
                  Border.all(color: AppColors.accent.withValues(alpha: 0.25)),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.auto_delete_rounded,
                    size: 16, color: AppColors.accent),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '收藏歌曲会利用空闲时段（暂停/未播放）后台缓存原码率；'
                    '未收藏歌曲统一缓存 128K 省流版（含下一首预缓存），'
                    '本身 ≤192K 的轻曲目直接缓存原文件；'
                    '超过总上限时优先删除高码率原文件，省流 128K 有独立配额（默认 5 GB），'
                    '同曲已缓存原文件后超过 7 天未命中的 128K 副本会自动清理；'
                    '正在播放与预取中的歌曲不会被清理。',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed:
                  stats.entryCount == 0 ? null : () => _confirmClear(cache),
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.danger,
                side:
                    BorderSide(color: AppColors.danger.withValues(alpha: 0.5)),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
              label: const Text('清空全部缓存'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPowerampCard(CacheStats stats) {
    final canExport = stats.supported && stats.external && !_exportingPlaylist;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.queue_music_rounded,
                  size: 18, color: AppColors.accent),
              const SizedBox(width: 8),
              const Text(
                'Poweramp 曲库',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: AppColors.accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: const Text(
                  'Music/yue',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: AppColors.accent,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          const Text(
            'Poweramp → 设置 → 音乐文件夹 添加「内部存储/Music/yue」并重新扫描：'
            '已缓存歌曲会以「歌手 - 歌名」文件出现；点下方按钮还会生成全库播放列表'
            '（本地曲库.m3u8），Poweramp 扫描或在文件管理器打开该文件即可看到全部歌曲。'
            '播放列表地址为 127.0.0.1 的本机流代理：已缓存歌曲离线直放，未缓存歌曲经 App 的 P2P 隧道在线拉流。'
            '请保持下方「后台保活」开启，否则切到 Poweramp 后 App 会被系统冻结导致播放失败；'
            '每次打开 App 会自动刷新播放列表。',
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '后台保活',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      '切到 Poweramp 播放时保持流代理在线（显示常驻通知）',
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.35,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              Switch(
                value: widget.controller.powerampKeepAlive,
                onChanged: (value) =>
                    widget.controller.setPowerampKeepAliveEnabled(value),
              ),
            ],
          ),
          const SizedBox(height: 6),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: canExport ? _exportPlaylist : null,
              icon: _exportingPlaylist
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.playlist_add_rounded, size: 18),
              label: Text(_exportingPlaylist ? '正在生成…' : '导出 / 更新全库播放列表'),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 11),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ),
          if (!stats.external) ...[
            const SizedBox(height: 8),
            const Text(
              '需先授权并使用 内部存储/Music/yue 目录后才能导出播放列表。',
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: AppColors.warning,
              ),
            ),
          ],
          if (_playlistStatus != null) ...[
            const SizedBox(height: 8),
            Text(
              _playlistStatus!,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: _playlistError ? AppColors.danger : AppColors.success,
              ),
            ),
          ] else if (widget.controller.powerampPlaylistError != null) ...[
            const SizedBox(height: 8),
            Text(
              '自动刷新失败：${widget.controller.powerampPlaylistError}',
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: AppColors.danger,
              ),
            ),
          ] else if (widget.controller.powerampPlaylistUpdatedAt != null) ...[
            const SizedBox(height: 8),
            Text(
              '最近更新：${_formatPlaylistTime(widget.controller.powerampPlaylistUpdatedAt!)}',
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: AppColors.success,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildNextPrefetchCard() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        children: [
          const Icon(Icons.auto_awesome_rounded,
              size: 18, color: AppColors.accent),
          const SizedBox(width: 8),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '下一首预缓存',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
                SizedBox(height: 3),
                Text(
                  '播放任意列表时提前缓存下一首：当前歌曲缓存完成后再处理，最多只多缓存一首'
                  '（非收藏重曲目缓存 128K 省流版，轻曲目直接缓存原文件），切换下一首更流畅。',
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.35,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          Switch(
            key: const ValueKey('next-prefetch-switch'),
            value: widget.controller.nextPrefetchEnabled,
            onChanged: (value) =>
                widget.controller.setNextPrefetchEnabled(value),
          ),
        ],
      ),
    );
  }

  Widget _buildBluetoothCard() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        children: [
          const Icon(Icons.headphones_rounded,
              size: 18, color: AppColors.accent),
          const SizedBox(width: 8),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '蓝牙耳机自动控制',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
                SizedBox(height: 3),
                Text(
                  '暂停时连上蓝牙耳机自动继续播放（渐入）；断开蓝牙耳机自动暂停（渐出）。'
                  '若有其它播放器正在放歌则不会抢播。',
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.35,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          Switch(
            value: widget.controller.bluetoothAutoPlay,
            onChanged: (value) =>
                widget.controller.setBluetoothAutoPlayEnabled(value),
          ),
        ],
      ),
    );
  }

  Widget _buildLocationCard(CacheStats stats, AudioCache cache) {
    final badge = stats.external ? '内部存储 / Music/yue' : '应用私有目录';
    final badgeColor = stats.external ? AppColors.success : AppColors.warning;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.folder_outlined,
                  size: 18, color: AppColors.accent),
              const SizedBox(width: 8),
              const Text(
                '缓存目录',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  badge,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: badgeColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            stats.rootPath.isEmpty ? '—' : stats.rootPath,
            style: const TextStyle(
              fontSize: 11.5,
              height: 1.4,
              color: AppColors.textSecondary,
            ),
          ),
          if (stats.needsPermission) ...[
            const SizedBox(height: 10),
            const Text(
              '未获得「所有文件访问」权限，缓存暂存在应用私有目录。授权后将自动切换到 内部存储/Music/yue。',
              style: TextStyle(
                fontSize: 12,
                height: 1.4,
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => cache.requestStorageAccess(),
                icon: const Icon(Icons.folder_shared_rounded, size: 17),
                label: const Text('前往授权'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _UnsupportedView extends StatelessWidget {
  const _UnsupportedView();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.fromLTRB(24, 20, 24, 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.sd_storage_rounded,
              size: 40, color: AppColors.textSecondary),
          SizedBox(height: 10),
          Text(
            '当前平台不支持本地缓存',
            style: TextStyle(color: AppColors.textSecondary),
          ),
        ],
      ),
    );
  }
}

class _PresetChip extends StatelessWidget {
  const _PresetChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: selected
              ? AppColors.accent.withValues(alpha: 0.22)
              : AppColors.surfaceHigh,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected ? AppColors.accent : AppColors.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? AppColors.accent : AppColors.textSecondary,
          ),
        ),
      ),
    );
  }
}
