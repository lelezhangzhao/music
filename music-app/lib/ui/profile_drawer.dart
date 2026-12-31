import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../services/app_controller.dart';
import '../services/connection_manager.dart';
import '../services/p2p_connection.dart';
import '../services/p2p_diagnostics.dart';
import '../services/tiangong_controller.dart';
import 'cache_sheet.dart';
import 'theme.dart';

/// 左侧「我的」侧边栏里可触发的动作，由首页统一分发。
enum ProfileAction {
  dailyRecommend,
  history,
  favorites,
  cache,
  diagnostics,
  tiangong,
  update,
  logout,
}

class ProfileDrawer extends StatelessWidget {
  const ProfileDrawer({
    super.key,
    required this.controller,
    required this.onAction,
    required this.onClose,
  });

  final AppController controller;
  final ValueChanged<ProfileAction> onAction;
  final VoidCallback onClose;

  static const double _minWidth = 260;
  static const double _maxWidth = 320;

  /// 侧边栏宽度：屏宽一半，窄屏保底 260、宽屏封顶 320，且至少留 56dp 遮罩可点。
  static double widthFor(Size screen) {
    final half = screen.width * 0.5;
    final width = half.clamp(_minWidth, _maxWidth).toDouble();
    return math.min(width, math.max(0, screen.width - 56));
  }

  @override
  Widget build(BuildContext context) {
    final width = widthFor(MediaQuery.sizeOf(context));
    final cache = controller.audioCache;
    final update = controller.update;
    final connection = controller.connection;
    final history = controller.playbackHistory;
    final listenables = <Listenable>[
      controller,
      if (cache != null) cache,
      if (update != null) update,
      if (connection != null) connection,
      if (history != null) history,
    ];
    return Drawer(
      width: width,
      backgroundColor: AppColors.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      semanticLabel: '我的',
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.horizontal(right: Radius.circular(22)),
        side: BorderSide(color: AppColors.border),
      ),
      child: SafeArea(
        right: false,
        child: AnimatedBuilder(
          animation: Listenable.merge(listenables),
          builder: (context, _) => _ProfileDrawerBody(
            controller: controller,
            onAction: onAction,
            onClose: onClose,
          ),
        ),
      ),
    );
  }
}

class _ProfileDrawerBody extends StatelessWidget {
  const _ProfileDrawerBody({
    required this.controller,
    required this.onAction,
    required this.onClose,
  });

  final AppController controller;
  final ValueChanged<ProfileAction> onAction;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final cache = controller.audioCache;
    final stats = cache?.stats;
    final update = controller.update;
    final hasUpdate = update?.hasUpdate == true;
    final release = update?.release;
    final versionLabel = update?.currentVersionLabel ?? '—';
    final server = _serverHost(controller.api?.baseUrl ?? controller.serverUrl ?? '');
    final username = controller.username ?? '未登录';
    final favorites = controller.favorites.length;
    final historyCount = controller.playbackHistory?.length ?? 0;
    final cacheSupported = stats?.supported == true;
    final entryCount = cacheSupported ? '${stats!.trackCount} 首' : '—';
    final usedBytes = cacheSupported ? formatCacheBytes(stats!.usedBytes) : '—';
    final connection = controller.connection;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 6, 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Image.asset(
                  'assets/logo.png',
                  width: 46,
                  height: 46,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 2),
                    Text(
                      username,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      server.isEmpty ? '音乐保存在本地' : server,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSecondary,
                      ),
                    ),
                    if (connection != null) ...[
                      const SizedBox(height: 5),
                      _ConnectionLine(connection: connection),
                    ],
                  ],
                ),
              ),
              IconButton(
                tooltip: '关闭侧边栏',
                onPressed: onClose,
                visualDensity: VisualDensity.compact,
                icon: const Icon(
                  Icons.close_rounded,
                  size: 20,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _card(
                  child: Column(
                    children: [
                      _StatRow(label: '我的收藏', value: '$favorites 首'),
                      _rowDivider(),
                      _StatRow(label: '已缓存', value: entryCount),
                      _rowDivider(),
                      _StatRow(label: '缓存占用', value: usedBytes),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                const Padding(
                  padding: EdgeInsets.only(left: 2, bottom: 8),
                  child: Text(
                    '常用功能',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
                _card(
                  child: Column(
                    children: [
                      _ActionRow(
                        icon: Icons.auto_awesome_rounded,
                        iconColor: AppColors.accent,
                        title: '每日推荐',
                        subtitle: '根据你的听歌风格 · 每日 30 首',
                        onTap: () => onAction(ProfileAction.dailyRecommend),
                      ),
                      _rowDivider(),
                      _ActionRow(
                        icon: Icons.favorite_rounded,
                        iconColor: AppColors.danger,
                        title: '我的收藏',
                        subtitle: '$favorites 首',
                        onTap: () => onAction(ProfileAction.favorites),
                      ),
                      _rowDivider(),
                      _ActionRow(
                        icon: Icons.history_rounded,
                        iconColor: AppColors.accent2,
                        title: '播放记录',
                        subtitle: historyCount == 0
                            ? '暂无播放记录'
                            : '最近 $historyCount 条',
                        onTap: () => onAction(ProfileAction.history),
                      ),
                      _rowDivider(),
                      _ActionRow(
                        icon: Icons.sd_storage_rounded,
                        title: '缓存设置',
                        subtitle: cacheSupported
                            ? '已缓存 ${stats!.trackCount} 首 · ${formatCacheBytes(stats.usedBytes)}'
                            : '当前平台不支持本地缓存',
                        onTap: () => onAction(ProfileAction.cache),
                      ),
                      _rowDivider(),
                      _ActionRow(
                        icon: Icons.monitor_heart_rounded,
                        iconColor: connection?.isConnected == true
                            ? AppColors.success
                            : AppColors.warning,
                        title: '连接诊断',
                        subtitle: _connectionSummary(connection),
                        onTap: () => onAction(ProfileAction.diagnostics),
                      ),
                      if (username == tiangongOwnerUsername) ...[
                        _rowDivider(),
                        _ActionRow(
                          icon: Icons.architecture_rounded,
                          iconColor: AppColors.accent2,
                          title: '天工坊',
                          subtitle: '在 App 里直接提需求改功能',
                          onTap: () => onAction(ProfileAction.tiangong),
                        ),
                      ],
                      if (update?.supported == true) ...[
                        _rowDivider(),
                        _ActionRow(
                          icon: Icons.system_update_rounded,
                          iconColor:
                              hasUpdate ? AppColors.accent : AppColors.textSecondary,
                          title: '应用更新',
                          titleColor:
                              hasUpdate ? AppColors.accent : AppColors.textPrimary,
                          subtitle: hasUpdate && release != null
                              ? '发现新版本 v${release.versionName} (${release.versionCode})'
                              : '当前版本 $versionLabel',
                          subtitleColor: hasUpdate ? AppColors.accent : null,
                          trailingDot: hasUpdate,
                          onTap: () => onAction(ProfileAction.update),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _card(
                child: _ActionRow(
                  icon: Icons.logout_rounded,
                  iconColor: AppColors.danger,
                  title: '退出登录',
                  titleColor: AppColors.danger,
                  onTap: () => onAction(ProfileAction.logout),
                ),
              ),
              const SizedBox(height: 10),
              Center(
                child: Text(
                  update?.supported == true ? '本地曲库 $versionLabel' : '本地曲库',
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _card({required Widget child}) {
    return Material(
      color: AppColors.surfaceHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: AppColors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }

  Widget _rowDivider() => const Divider(
        height: 1,
        thickness: 1,
        color: AppColors.border,
      );

  String _connectionSummary(ConnectionManager? connection) {
    if (connection == null) return '未登录';
    if (connection.isConnected) {
      final modeText = connection.mode == LinkMode.relay
          ? '中继'
          : connection.mode == LinkMode.direct
              ? 'P2P 直连'
              : '已连接';
      final nat = connection.natReport;
      if (nat != null && nat.kind != NatKind.unknown) {
        return '$modeText · NAT ${nat.shortLabel}';
      }
      return '$modeText · 点击查看诊断';
    }
    switch (connection.status) {
      case LinkStatus.connecting:
        return '连接中…';
      case LinkStatus.reconnecting:
        return '重连中…';
      case LinkStatus.failed:
        return '未连接 · 点击查看原因';
      case LinkStatus.idle:
      case LinkStatus.connected:
        return '未连接';
    }
  }

  String _serverHost(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) return trimmed;
    return uri.port > 0 ? '${uri.host}:${uri.port}' : uri.host;
  }
}

class _ConnectionLine extends StatelessWidget {
  const _ConnectionLine({required this.connection});

  final ConnectionManager connection;

  @override
  Widget build(BuildContext context) {
    Color color;
    String label;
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
        break;
      case LinkStatus.reconnecting:
        color = AppColors.warning;
        label = '重连中';
        break;
      case LinkStatus.failed:
      case LinkStatus.idle:
        color = AppColors.danger;
        label = '未连接';
        break;
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w500,
              color: color,
            ),
          ),
        ),
      ],
    );
  }
}

class _StatRow extends StatelessWidget {
  const _StatRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 12.5,
              color: AppColors.textSecondary,
            ),
          ),
          const Spacer(),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _ActionRow extends StatelessWidget {
  const _ActionRow({
    required this.icon,
    required this.title,
    required this.onTap,
    this.iconColor = AppColors.textSecondary,
    this.titleColor = AppColors.textPrimary,
    this.subtitle,
    this.subtitleColor,
    this.trailingDot = false,
  });

  final IconData icon;
  final String title;
  final VoidCallback onTap;
  final Color iconColor;
  final Color titleColor;
  final String? subtitle;
  final Color? subtitleColor;
  final bool trailingDot;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      splashColor: AppColors.accent.withValues(alpha: 0.12),
      highlightColor: AppColors.accent.withValues(alpha: 0.06),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 50),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              Icon(icon, size: 20, color: iconColor),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: titleColor,
                      ),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: subtitleColor ?? AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (trailingDot)
                Container(
                  width: 8,
                  height: 8,
                  margin: const EdgeInsets.only(right: 6),
                  decoration: const BoxDecoration(
                    color: AppColors.danger,
                    shape: BoxShape.circle,
                  ),
                ),
              const Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: AppColors.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
