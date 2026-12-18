import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/app_update_controller.dart';
import 'theme.dart';

Future<void> showUpdateSheet(
  BuildContext context, {
  required AppUpdateController controller,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => UpdateSheet(controller: controller),
  );
}

/// 应用更新底部弹层：展示版本信息、差分/全量下载进度、安装权限与安装入口。
class UpdateSheet extends StatefulWidget {
  const UpdateSheet({super.key, required this.controller});

  final AppUpdateController controller;

  @override
  State<UpdateSheet> createState() => _UpdateSheetState();
}

class _UpdateSheetState extends State<UpdateSheet> {
  @override
  void initState() {
    super.initState();
    final controller = widget.controller;
    if (!controller.busy) {
      unawaited(controller.checkForUpdate());
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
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
            animation: controller,
            builder: (context, _) => _buildBody(controller),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(AppUpdateController controller) {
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
          const SizedBox(height: 14),
          Row(
            children: [
              const Text(
                '应用更新',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textPrimary,
                ),
              ),
              const Spacer(),
              Text(
                '当前 ${controller.currentVersionLabel}',
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (!controller.supported)
            _buildUnsupported()
          else if (controller.release != null && controller.hasUpdate)
            _buildUpdateCard(controller)
          else if (controller.stage == AppUpdateStage.checking)
            _buildCheckingCard()
          else if (controller.stage == AppUpdateStage.error &&
              controller.errorMessage != null)
            _buildErrorCard(controller)
          else
            _buildUpToDateCard(controller),
        ],
      ),
    );
  }

  Widget _card({required Widget child}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: child,
    );
  }

  Widget _buildUnsupported() {
    return _card(
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.info_outline_rounded,
                  size: 18, color: AppColors.textSecondary),
              SizedBox(width: 8),
              Text(
                '当前平台不支持应用内更新',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
            ],
          ),
          SizedBox(height: 8),
          Text(
            '热更新仅支持 Android 客户端，其他平台请使用对应的安装包。',
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCheckingCard() {
    return _card(
      child: const Row(
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: AppColors.accent,
            ),
          ),
          SizedBox(width: 12),
          Text(
            '正在检查更新…',
            style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorCard(AppUpdateController controller) {
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: const [
              Icon(Icons.error_outline_rounded,
                  size: 18, color: AppColors.danger),
              SizedBox(width: 8),
              Text(
                '检查更新失败',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            controller.errorMessage ?? '请检查网络后重试',
            style: const TextStyle(
              fontSize: 12.5,
              height: 1.4,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: controller.busy
                  ? null
                  : () => unawaited(controller.checkForUpdate()),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重试'),
              style: _primaryButtonStyle(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUpToDateCard(AppUpdateController controller) {
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: const [
              Icon(Icons.check_circle_outline_rounded,
                  size: 18, color: AppColors.success),
              SizedBox(width: 8),
              Text(
                '已是最新版本',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '当前版本 ${controller.currentVersionLabel}，有新版本发布时会在顶部提示。',
            style: const TextStyle(
              fontSize: 12,
              height: 1.4,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: controller.busy
                  ? null
                  : () => unawaited(controller.checkForUpdate()),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: Text(controller.busy ? '正在检查…' : '检查更新'),
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.accent,
                side:
                    BorderSide(color: AppColors.accent.withValues(alpha: 0.5)),
                padding: const EdgeInsets.symmetric(vertical: 11),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUpdateCard(AppUpdateController controller) {
    final release = controller.release!;
    final notes = controller.releaseNotes(release);
    final patch = controller.patch;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.system_update_rounded,
                  size: 18, color: AppColors.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '新版本 v${release.versionName}',
                  style: const TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                  ),
                ),
              ),
              if (release.mandatory)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: AppColors.danger.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Text(
                    '强制更新',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: AppColors.danger,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '版本号 ${release.versionCode}'
            '${release.publishedAt.isNotEmpty ? ' · ${_formatPublishedAt(release.publishedAt)}' : ''}',
            style: const TextStyle(
              fontSize: 11.5,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            notes.isEmpty ? '本次更新未填写说明。' : notes,
            style: const TextStyle(
              fontSize: 12.5,
              height: 1.5,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                patch != null ? Icons.compress_rounded : Icons.archive_rounded,
                size: 15,
                color: patch != null ? AppColors.success : AppColors.accent2,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  patch != null
                      ? '差分更新 ${_formatBytes(patch.size)}'
                          '（完整包 ${_formatBytes(release.apkSize)}，节省 ${_formatBytes(controller.savedBytes)}）'
                      : '完整安装包 ${_formatBytes(release.apkSize)}',
                  style: const TextStyle(
                    fontSize: 11.5,
                    height: 1.4,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
          if (controller.downloading) ...[
            const SizedBox(height: 12),
            Text(
              controller.stage == AppUpdateStage.applying
                  ? (controller.usingPatch ? '正在应用差分补丁并校验…' : '正在校验安装包…')
                  : (controller.usingPatch ? '正在下载差分补丁…' : '正在下载完整安装包…'),
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
              ),
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: LinearProgressIndicator(
                value: controller.stage == AppUpdateStage.applying
                    ? null
                    : controller.progress,
                minHeight: 6,
                backgroundColor: AppColors.border,
                valueColor:
                    const AlwaysStoppedAnimation<Color>(AppColors.accent),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              controller.stage == AppUpdateStage.applying
                  ? '正在生成安装包，请勿退出应用…'
                  : '${((controller.progress ?? 0) * 100).toStringAsFixed(0)}% · '
                      '${_formatBytes(controller.downloadedBytes)} / ${_formatBytes(controller.totalBytes)}',
              style: const TextStyle(
                fontSize: 11.5,
                color: AppColors.textSecondary,
              ),
            ),
          ],
          if (controller.stage == AppUpdateStage.permissionRequired) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              decoration: BoxDecoration(
                color: AppColors.warning.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                    color: AppColors.warning.withValues(alpha: 0.35)),
              ),
              child: const Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.warning_amber_rounded,
                      size: 16, color: AppColors.warning),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '需要允许本应用「安装未知应用」。授权后返回本应用会自动继续安装。',
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.4,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (controller.installerOpened &&
              controller.stage == AppUpdateStage.readyToInstall) ...[
            const SizedBox(height: 10),
            const Text(
              '已打开系统安装界面，请按提示完成安装；覆盖安装会保留本机数据。',
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: AppColors.success,
              ),
            ),
          ],
          if (controller.errorMessage != null &&
              controller.stage == AppUpdateStage.error) ...[
            const SizedBox(height: 10),
            Text(
              controller.errorMessage!,
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: AppColors.danger,
              ),
            ),
          ],
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: _buildPrimaryButton(controller),
          ),
          const SizedBox(height: 4),
          Center(
            child: TextButton(
              onPressed: controller.busy
                  ? null
                  : () => unawaited(controller.checkForUpdate()),
              child: Text(controller.busy ? '请稍候…' : '重新检查更新'),
            ),
          ),
          const SizedBox(height: 2),
          const Text(
            '下载完成后由系统安装器覆盖安装（沿用同一签名），曲库缓存、收藏与播放记录都会保留。',
            style: TextStyle(
              fontSize: 11,
              height: 1.4,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPrimaryButton(AppUpdateController controller) {
    if (controller.busy && !controller.downloading) {
      return FilledButton.icon(
        onPressed: null,
        icon: const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
        ),
        label: const Text('正在检查更新…'),
        style: _primaryButtonStyle(),
      );
    }
    if (controller.downloading) {
      return FilledButton.icon(
        onPressed: null,
        icon: const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
        ),
        label: Text(
          controller.stage == AppUpdateStage.applying ? '正在准备更新…' : '正在下载更新…',
        ),
        style: _primaryButtonStyle(),
      );
    }
    if (controller.stage == AppUpdateStage.permissionRequired) {
      return FilledButton.icon(
        onPressed: () => unawaited(controller.openInstallPermissionSettings()),
        icon: const Icon(Icons.settings_rounded, size: 18),
        label: const Text('去授权「安装未知应用」'),
        style: _primaryButtonStyle(),
      );
    }
    if (controller.stage == AppUpdateStage.readyToInstall &&
        controller.readyToInstall) {
      return FilledButton.icon(
        onPressed: () => unawaited(controller.installReady()),
        icon: const Icon(Icons.install_mobile_rounded, size: 18),
        label: Text(controller.installerOpened ? '重新打开安装界面' : '安装更新'),
        style: _primaryButtonStyle(),
      );
    }
    final label = controller.errorMessage != null ? '重试更新' : '下载并安装';
    return FilledButton.icon(
      onPressed: () => unawaited(controller.downloadAndInstall()),
      icon: const Icon(Icons.system_update_alt_rounded, size: 18),
      label: Text(label),
      style: _primaryButtonStyle(),
    );
  }

  ButtonStyle _primaryButtonStyle() {
    return FilledButton.styleFrom(
      padding: const EdgeInsets.symmetric(vertical: 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
      ),
    );
  }

  static String _formatPublishedAt(String raw) {
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) return raw;
    final local = parsed.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    if (unit == 0) return '${value.toStringAsFixed(0)} B';
    final text =
        value >= 100 ? value.toStringAsFixed(0) : value.toStringAsFixed(1);
    return '$text ${units[unit]}';
  }
}
