import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/app_release.dart';
import '../models/dev_task.dart';
import 'api_client.dart';
import 'app_update_bridge.dart';
import 'update_engine.dart';
import 'update_engine_base.dart';

/// 天工坊仅对 owner 账号开放（与服务端配置一致）。
const String tiangongOwnerUsername = 'lelezhangzhao';

/// worker 写入的进展摘要消息前缀。
const String tiangongProgressPrefix = '[进展] ';

const Map<String, String> tiangongStatusLabels = {
  'queued': '排队中',
  'running': '开发中',
  'waiting': '等待确认',
  'testing': '测试中',
  'building': '打包中',
  'planned': '方案已完成',
  'checked': '自检通过',
  'ready': '待验收',
  'approved': '已申请发布',
  'failed': '未完成',
  'cancelled': '已取消',
};

const Set<String> _activeStatuses = {
  'queued',
  'running',
  'waiting',
  'testing',
  'building',
};

String tiangongStatusLabel(String status) =>
    tiangongStatusLabels[status] ?? '状态未知';

/// 天工坊页面控制器：轮询任务、提交需求/答复/取消/验收/继续修改，以及下载安装试包。
class TiangongController extends ChangeNotifier {
  TiangongController({
    required TiangongRemote remote,
    required String? Function() usernameProvider,
    AppUpdateBridge? bridge,
    UpdateEngine? engine,
    this.onToast,
    this.onNewWaiting,
  })  : _remote = remote,
        _usernameProvider = usernameProvider,
        bridge = bridge ?? createAppUpdateBridge(),
        _engine = engine ?? createUpdateEngine();

  final TiangongRemote _remote;
  final String? Function() _usernameProvider;
  final AppUpdateBridge bridge;
  final UpdateEngine _engine;
  final void Function(String message)? onToast;
  final void Function()? onNewWaiting;

  List<DevTask> tasks = const [];
  String? selectedId;
  bool online = false;
  bool busy = false;
  String? errorMessage;

  /// 正在下载的试包构建 id 与进度（0~1）。
  String? downloadingBuildId;
  int downloadReceived = 0;
  int downloadTotal = 0;

  bool _attached = false;
  bool _visible = true;
  bool _newConversation = false;
  Timer? _timer;
  int _generation = 0;
  String? _pendingInstallPath;
  bool _disposed = false;

  bool get eligible => _usernameProvider() == tiangongOwnerUsername;

  bool get downloading => downloadingBuildId != null;

  double get downloadProgress {
    if (downloadTotal <= 0) return 0;
    return (downloadReceived / downloadTotal).clamp(0.0, 1.0);
  }

  bool get hasWaiting => tasks.any((t) => t.status == 'waiting');

  DevTask? get current {
    final id = selectedId;
    if (id == null) return null;
    for (final t in tasks) {
      if (t.id == id) return t;
    }
    return null;
  }

  static bool statusIsActive(String status) => _activeStatuses.contains(status);

  /// 打开页面时开始轮询（可见时 4 秒，后台 15 秒）。
  void attach() {
    if (_attached) return;
    _attached = true;
    if (!eligible) {
      tasks = const [];
      selectedId = null;
      online = false;
      _notify();
      return;
    }
    _schedule(0);
  }

  /// 离开页面时停止轮询。
  void detach() {
    _attached = false;
    _timer?.cancel();
    _timer = null;
  }

  void setVisible(bool visible) {
    _visible = visible;
    if (visible && _attached) _schedule(0);
  }

  void _schedule(int delayMs) {
    _timer?.cancel();
    if (!_attached) return;
    _timer = Timer(Duration(milliseconds: delayMs), () => refresh());
  }

  void selectTask(String? id) {
    _newConversation = false;
    selectedId = id;
    _notify();
  }

  /// 开始一段新对话（清空当前选中，提交后自动选中新任务）。
  void startNewConversation() {
    _newConversation = true;
    selectedId = null;
    _notify();
  }

  void _ensureSelection() {
    if (selectedId != null && current != null) return;
    if (_newConversation) {
      selectedId = null;
      return;
    }
    if (tasks.isEmpty) {
      selectedId = null;
      return;
    }
    DevTask? pick;
    for (final t in tasks) {
      if (t.status == 'waiting') {
        pick = t;
        break;
      }
    }
    pick ??= tasks.first;
    selectedId = pick.id;
  }

  Future<void> refresh() async {
    if (!_attached) return;
    if (busy) {
      _schedule(_visible ? 4000 : 15000);
      return;
    }
    final gen = ++_generation;
    if (!eligible) {
      tasks = const [];
      selectedId = null;
      online = false;
      _newConversation = false;
      _notify();
      _schedule(15000);
      return;
    }
    try {
      final data = await _remote.devTasks();
      if (gen != _generation) return;
      final previousWaitingIds = <String>{};
      for (final t in tasks) {
        final q = t.question;
        if (t.status == 'waiting' && q != null) previousWaitingIds.add(q.id);
      }
      final newWaiting = data.tasks.any((t) =>
          t.status == 'waiting' &&
          t.question != null &&
          !previousWaitingIds.contains(t.question!.id));
      online = data.online;
      errorMessage = null;
      tasks = data.tasks;
      _ensureSelection();
      _notify();
      if (newWaiting) onNewWaiting?.call();
    } catch (_) {
      if (gen != _generation) return;
      errorMessage = '连接失败 · 将自动重试';
      _notify();
    } finally {
      if (gen == _generation && _attached) {
        _schedule(_visible ? 4000 : 15000);
      }
    }
  }

  Future<void> createTask(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      onToast?.call('请填写内容');
      return;
    }
    if (trimmed.length > 8192) {
      onToast?.call('内容过长，请减少至 8192 字以内');
      return;
    }
    await _run(() async {
      final task = await _remote.devCreate(trimmed);
      _newConversation = false;
      selectedId = task.id;
      tasks = [task, ...tasks.where((t) => t.id != task.id)];
      _notify();
    });
  }

  Future<void> reply(
    String taskId,
    String questionId,
    String text, {
    bool? allow,
  }) async {
    if (questionId.isEmpty) return;
    await _run(() async {
      final task = await _remote.devReply(
        taskId,
        questionId,
        text,
        allow: allow,
      );
      _applyTask(task);
    });
  }

  Future<void> cancel(String taskId) => _run(() async {
        final task = await _remote.devCancel(taskId);
        _applyTask(task);
      });

  Future<void> approve(String taskId) => _run(() async {
        final task = await _remote.devApprove(taskId);
        _applyTask(task);
      });

  Future<void> continueTask(String taskId, String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      onToast?.call('请填写内容');
      return;
    }
    if (trimmed.length > 8192) {
      onToast?.call('内容过长，请减少至 8192 字以内');
      return;
    }
    await _run(() async {
      final task = await _remote.devContinue(taskId, trimmed);
      _applyTask(task);
    });
  }

  void _applyTask(DevTask task) {
    _newConversation = false;
    selectedId = task.id;
    final exists = tasks.any((t) => t.id == task.id);
    tasks = exists
        ? tasks.map((t) => t.id == task.id ? task : t).toList()
        : [task, ...tasks];
    _notify();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (busy || !eligible) return;
    busy = true;
    _notify();
    try {
      await action();
    } catch (e) {
      onToast?.call(_describeError(e));
    } finally {
      busy = false;
      _notify();
      unawaited(refresh());
    }
  }

  /// 下载试包并拉起系统安装器；权限不足时跳转授权页，返回后自动继续。
  Future<void> downloadAndInstall(DevBuild build) async {
    if (downloading) return;
    if (!RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(build.sha256)) {
      onToast?.call('安装包不可用');
      return;
    }
    if (build.size <= 0) {
      onToast?.call('安装包信息不完整，请重试');
      return;
    }
    final info = await bridge.getAppInfo();
    if (info == null || info.updatesDir.isEmpty) {
      onToast?.call('当前平台不支持应用内安装');
      return;
    }
    downloadingBuildId = build.id;
    downloadReceived = 0;
    downloadTotal = build.size;
    _notify();
    try {
      await _engine.ensureDir(info.updatesDir);
      final target = _joinPath(info.updatesDir, 'tiangong-${build.id}.apk');
      var ready = false;
      if (await _engine.exists(target) &&
          await _engine.length(target) == build.size) {
        try {
          final sha = (await bridge.sha256File(target)).toLowerCase();
          if (sha == build.sha256.toLowerCase()) ready = true;
        } catch (_) {}
      }
      if (!ready) {
        await _remote.devDownloadBuild(
          build: build,
          targetPath: target,
          sha256Of: bridge.sha256File,
          onProgress: (received, total) {
            downloadReceived = received;
            if (total > 0) downloadTotal = total;
            _notify();
          },
        );
      }
      final inspected = await bridge.inspectApk(target);
      if (inspected == null) {
        await _engine.delete(target);
        throw Exception('无法解析下载的安装包');
      }
      await _install(target);
    } catch (e) {
      onToast?.call(_describeError(e));
    } finally {
      downloadingBuildId = null;
      downloadReceived = 0;
      downloadTotal = 0;
      _notify();
    }
  }

  Future<void> _install(String path) async {
    final allowed = await bridge.canRequestInstall();
    if (!allowed) {
      _pendingInstallPath = path;
      await bridge.openInstallPermissionSettings();
      onToast?.call('请在系统设置中允许安装未知应用，返回后继续');
      return;
    }
    _pendingInstallPath = null;
    final result = await bridge.installApk(path);
    if (result.ok) {
      onToast?.call('已打开系统安装界面');
    } else if (result.status == 'permission_required') {
      _pendingInstallPath = path;
      await bridge.openInstallPermissionSettings();
      onToast?.call('请在系统设置中允许安装未知应用，返回后继续');
    } else if (result.status == 'file_not_found') {
      throw Exception('安装包已不存在，请重新下载');
    } else {
      throw Exception(
        result.message?.isNotEmpty == true
            ? result.message!
            : '无法打开系统安装界面',
      );
    }
  }

  /// 从系统授权页/安装器返回时调用：权限已授予则继续安装。
  Future<void> handleAppResumed() async {
    final path = _pendingInstallPath;
    if (path == null || downloading) return;
    bool allowed;
    try {
      allowed = await bridge.canRequestInstall();
    } catch (_) {
      allowed = false;
    }
    if (!allowed) return;
    _pendingInstallPath = null;
    try {
      await _install(path);
    } catch (e) {
      onToast?.call(_describeError(e));
    }
  }

  String _describeError(Object e) {
    if (e is ApiException) return e.message;
    if (e is AppUpdateException) return e.message;
    if (e is PlatformException) return e.message ?? '操作失败';
    var text = e.toString();
    if (text.startsWith('Exception: ')) {
      text = text.substring('Exception: '.length);
    }
    return text;
  }

  static String _joinPath(String dir, String name) {
    if (dir.endsWith('/')) return '$dir$name';
    return '$dir/$name';
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    detach();
    super.dispose();
  }
}
