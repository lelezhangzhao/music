import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/app_controller.dart';
import '../services/app_update_controller.dart';
import 'update_dialogs.dart';
import 'update_sheet.dart';

/// 监听应用更新控制器：打开 App 时弹出一次新版本提醒，更新完成后首次打开展示 Release Note。
class UpdatePromptHost extends StatefulWidget {
  const UpdatePromptHost({
    super.key,
    required this.controller,
    required this.child,
  });

  final AppController controller;
  final Widget child;

  @override
  State<UpdatePromptHost> createState() => _UpdatePromptHostState();
}

class _UpdatePromptHostState extends State<UpdatePromptHost> {
  AppUpdateController? _update;
  bool _scheduled = false;
  bool _showing = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    _bindUpdateController();
    WidgetsBinding.instance.addPostFrameCallback((_) => _onUpdateChanged());
  }

  @override
  void didUpdateWidget(covariant UpdatePromptHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _bindUpdateController();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _update?.removeListener(_onUpdateChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    _bindUpdateController();
    if (!widget.controller.initializing) _onUpdateChanged();
  }

  void _bindUpdateController() {
    final next = widget.controller.update;
    if (identical(next, _update)) return;
    _update?.removeListener(_onUpdateChanged);
    _update = next;
    _update?.addListener(_onUpdateChanged);
  }

  void _onUpdateChanged() {
    if (!mounted || _scheduled || _showing) return;
    if (widget.controller.initializing) return;
    final update = _update;
    if (update == null) return;
    if (update.pendingWhatsNewVersion == null &&
        update.pendingUpdateNoticeVersion == null) {
      return;
    }
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      unawaited(_presentPending());
    });
  }

  Future<void> _presentPending() async {
    if (!mounted || _showing) return;
    final update = _update;
    if (update == null) return;
    _showing = true;
    try {
      final whatsNewVersion = update.pendingWhatsNewVersion;
      if (whatsNewVersion != null) {
        final notes = update.pendingWhatsNewNotes;
        update.clearPendingWhatsNew();
        final current = update.current;
        await showWhatsNewDialog(
          context,
          versionCode: whatsNewVersion,
          versionName: current?.versionName ?? '',
          notes: notes,
        );
        if (!mounted) return;
      }
      final noticeVersion = update.pendingUpdateNoticeVersion;
      if (noticeVersion != null) {
        final release = update.release;
        update.clearPendingUpdateNotice();
        if (release != null && release.versionCode == noticeVersion) {
          final action = await showUpdateAvailableDialog(
            context,
            release: release,
            notes: update.releaseNotes(release),
          );
          if (action == 'open' && mounted) {
            await showUpdateSheet(context, controller: update);
          }
        }
      }
    } finally {
      _showing = false;
    }
    if (mounted) _onUpdateChanged();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
