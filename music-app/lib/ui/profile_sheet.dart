import 'package:flutter/material.dart';

import '../services/app_controller.dart';
import 'cache_sheet.dart';
import 'theme.dart';

/// 「我的」弹层里可触发的动作，由首页在弹层关闭后统一分发。
enum ProfileAction { favorites, cache, update, logout }

Future<ProfileAction?> showProfileSheet(
  BuildContext context, {
  required AppController controller,
}) {
  return showModalBottomSheet<ProfileAction>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    constraints: const BoxConstraints(maxWidth: 480),
    builder: (_) => _ProfileSheet(controller: controller),
  );
}

class _ProfileSheet extends StatelessWidget {
  const _ProfileSheet({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final cache = controller.audioCache;
    final update = controller.update;
    final listenables = <Listenable>[
      controller,
      if (cache != null) cache,
      if (update != null) update,
    ];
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
          child: AnimatedBuilder(
            animation: Listenable.merge(listenables),
            builder: (context, _) => _buildBody(context),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final cache = controller.audioCache;
    final stats = cache?.stats;
    final update = controller.update;
    final hasUpdate = update?.hasUpdate == true;
    final release = update?.release;
    final versionLabel = update?.currentVersionLabel ?? '—';
    final server = _serverHost(controller.api?.baseUrl ?? controller.serverUrl ?? '');
    final username = controller.username ?? '未登录';
    final favorites = controller.favorites.length;
    final cacheSupported = stats?.supported == true;
    final entryCount = cacheSupported ? '${stats!.entryCount} 首' : '—';
    final usedBytes = cacheSupported ? formatCacheBytes(stats!.usedBytes) : '—';

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 18),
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
          const SizedBox(height: 16),
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Image.asset(
                  'assets/logo.png',
                  width: 52,
                  height: 52,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      username,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      server.isEmpty ? '音乐保存在本地' : server,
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
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: AppColors.surfaceHigh,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: AppColors.border),
                ),
                child: Text(
                  versionLabel,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Container(
            decoration: BoxDecoration(
              color: AppColors.surfaceHigh,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.border),
            ),
            child: Row(
              children: [
                Expanded(
                  child: _StatCell(label: '我的收藏', value: '$favorites 首'),
                ),
                _divider(),
                Expanded(
                  child: _StatCell(label: '已缓存', value: entryCount),
                ),
                _divider(),
                Expanded(
                  child: _StatCell(label: '缓存占用', value: usedBytes),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          const Padding(
            padding: EdgeInsets.only(left: 2, bottom: 8),
            child: Text(
              '常用功能',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: AppColors.textSecondary,
              ),
            ),
          ),
          Container(
            decoration: BoxDecoration(
              color: AppColors.surfaceHigh,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.border),
            ),
            child: Column(
              children: [
                _ActionRow(
                  icon: Icons.favorite_rounded,
                  iconColor: AppColors.danger,
                  title: '我的收藏',
                  subtitle: '$favorites 首',
                  onTap: () =>
                      Navigator.of(context).pop(ProfileAction.favorites),
                ),
                _rowDivider(),
                _ActionRow(
                  icon: Icons.sd_storage_rounded,
                  title: '缓存设置',
                  subtitle: cacheSupported
                      ? '已缓存 ${stats!.entryCount} 首 · ${formatCacheBytes(stats.usedBytes)}'
                      : '当前平台不支持本地缓存',
                  onTap: () => Navigator.of(context).pop(ProfileAction.cache),
                ),
                if (update?.supported == true) ...[
                  _rowDivider(),
                  _ActionRow(
                    icon: Icons.system_update_rounded,
                    iconColor:
                        hasUpdate ? AppColors.accent : AppColors.textSecondary,
                    title: '应用更新',
                    titleColor: hasUpdate ? AppColors.accent : AppColors.textPrimary,
                    subtitle: hasUpdate && release != null
                        ? '发现新版本 v${release.versionName} (${release.versionCode})'
                        : '当前版本 $versionLabel',
                    subtitleColor: hasUpdate ? AppColors.accent : null,
                    trailingDot: hasUpdate,
                    onTap: () => Navigator.of(context).pop(ProfileAction.update),
                  ),
                ],
                _rowDivider(),
                _ActionRow(
                  icon: Icons.logout_rounded,
                  iconColor: AppColors.danger,
                  title: '退出登录',
                  titleColor: AppColors.danger,
                  onTap: () => Navigator.of(context).pop(ProfileAction.logout),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _divider() => Container(
        width: 1,
        height: 34,
        color: AppColors.border,
      );

  Widget _rowDivider() => const Divider(
        height: 1,
        thickness: 1,
        color: AppColors.border,
      );

  String _serverHost(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) return trimmed;
    return uri.port > 0 ? '${uri.host}:${uri.port}' : uri.host;
  }
}

class _StatCell extends StatelessWidget {
  const _StatCell({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 6),
      child: Column(
        children: [
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: AppColors.textPrimary,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            label,
            style: const TextStyle(
              fontSize: 11.5,
              color: AppColors.textSecondary,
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
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Icon(icon, size: 20, color: iconColor),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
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
    );
  }
}
