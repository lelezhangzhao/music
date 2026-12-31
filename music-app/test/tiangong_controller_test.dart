import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/dev_task.dart';
import 'package:music_app/services/api_client.dart';
import 'package:music_app/services/app_update_bridge.dart';
import 'package:music_app/services/tiangong_controller.dart';
import 'package:music_app/services/update_engine_base.dart';

class _FakeTiangongRemote implements TiangongRemote {
  _FakeTiangongRemote(this.state);

  DevTasksState state;
  final List<String> calls = [];
  final List<Map<String, Object?>> replies = [];
  String? downloadTarget;

  @override
  Future<DevTasksState> devTasks() async {
    calls.add('tasks');
    return state;
  }

  @override
  Future<DevTask> devCreate(String text) async {
    calls.add('create:$text');
    final task = DevTask(
      id: 'task-new',
      status: 'queued',
      messages: [DevMessage(role: 'user', text: text)],
    );
    state = DevTasksState(online: true, tasks: [task, ...state.tasks]);
    return task;
  }

  @override
  Future<DevTask> devReply(
    String taskId,
    String questionId,
    String text, {
    bool? allow,
  }) async {
    calls.add('reply:$taskId:$questionId:$text:$allow');
    replies.add({
      'taskId': taskId,
      'questionId': questionId,
      'text': text,
      'allow': allow,
    });
    final updated = DevTask(
      id: taskId,
      status: 'running',
      messages: const [
        DevMessage(role: 'user', text: '原需求'),
        DevMessage(role: 'assistant', text: '请确认'),
        DevMessage(role: 'user', text: '允许'),
      ],
    );
    state = DevTasksState(
      online: true,
      tasks: state.tasks.map((t) => t.id == taskId ? updated : t).toList(),
    );
    return updated;
  }

  @override
  Future<DevTask> devCancel(String taskId) async {
    calls.add('cancel:$taskId');
    final updated = DevTask(
      id: taskId,
      status: 'cancelled',
      messages: const [],
    );
    state = DevTasksState(
      online: true,
      tasks: state.tasks.map((t) => t.id == taskId ? updated : t).toList(),
    );
    return updated;
  }

  @override
  Future<DevTask> devContinue(String taskId, String text) async {
    calls.add('continue:$taskId:$text');
    final updated = DevTask(
      id: taskId,
      status: 'queued',
      messages: [DevMessage(role: 'user', text: text)],
    );
    state = DevTasksState(
      online: true,
      tasks: state.tasks.map((t) => t.id == taskId ? updated : t).toList(),
    );
    return updated;
  }

  @override
  Future<DevTask> devApprove(String taskId) async {
    calls.add('approve:$taskId');
    final updated = DevTask(
      id: taskId,
      status: 'approved',
      messages: const [],
    );
    state = DevTasksState(
      online: true,
      tasks: state.tasks.map((t) => t.id == taskId ? updated : t).toList(),
    );
    return updated;
  }

  @override
  Future<void> devDownloadBuild({
    required DevBuild build,
    required String targetPath,
    required Future<String> Function(String path) sha256Of,
    required void Function(int received, int total) onProgress,
  }) async {
    calls.add('download:${build.id}');
    downloadTarget = targetPath;
    onProgress(100, 200);
    onProgress(200, 200);
  }
}

class _FakeBridge implements AppUpdateBridge {
  _FakeBridge({this.installAllowed = true});

  bool installAllowed;
  String sha = '';
  String installedPath = '';
  bool openedSettings = false;
  bool inspected = false;

  @override
  Future<AppInfo?> getAppInfo() async => const AppInfo(
        packageName: 'com.localmusic.music_app',
        versionCode: 39,
        versionName: '0.2.37',
        sourceDir: '/data/app/base.apk',
        updatesDir: '/updates',
        signerSha256: '',
      );

  @override
  Future<String> sha256File(String path) async => sha;

  @override
  Future<ApkInspection?> inspectApk(String path) async {
    inspected = true;
    return const ApkInspection(
      packageName: 'com.localmusic.music_app.trial',
      versionCode: 100,
      versionName: 'trial',
      signerSha256: '',
    );
  }

  @override
  Future<bool> canRequestInstall() async => installAllowed;

  @override
  Future<bool> openInstallPermissionSettings() async {
    openedSettings = true;
    return true;
  }

  @override
  Future<InstallLaunchResult> installApk(String path) async {
    installedPath = path;
    return const InstallLaunchResult(ok: true, status: 'started');
  }

  @override
  Future<int> getFreeBytes(String path) async => 1 << 30;
}

class _FakeEngine implements UpdateEngine {
  final List<String> ensured = [];
  final List<String> deleted = [];

  @override
  Future<void> ensureDir(String path) async => ensured.add(path);

  @override
  Future<bool> exists(String path) async => false;

  @override
  Future<int> length(String path) async => 0;

  @override
  Future<void> delete(String path) async => deleted.add(path);

  @override
  Future<void> rename(String from, String to) async {}

  @override
  Future<List<String>> listFiles(String dir) async => const [];

  @override
  Future<void> download({
    required String url,
    required String targetPath,
    required int expectedSize,
    required String expectedSha256,
    required Future<String> Function(String path) sha256Of,
    required void Function(int received, int total) onProgress,
    Map<String, String>? headers,
  }) async {}

  @override
  Future<int> applyPatch({
    required String oldPath,
    required String patchPath,
    required String outputPath,
  }) async =>
      0;
}

DevTask _waitingTask() => const DevTask(
      id: 't1',
      status: 'waiting',
      messages: [
        DevMessage(role: 'user', text: '改标题'),
        DevMessage(role: 'assistant', text: '允许读取临时副本 lib/main.dart？'),
      ],
      question: DevQuestion(
        id: 'q1',
        kind: 'permission',
        text: '允许读取临时副本 lib/main.dart？',
      ),
    );

void main() {
  test('非 owner 账号不可用且不轮询', () async {
    final remote = _FakeTiangongRemote(
      const DevTasksState(online: true, tasks: []),
    );
    final controller = TiangongController(
      remote: remote,
      usernameProvider: () => 'alice',
    );
    controller.attach();
    await controller.refresh();
    expect(controller.eligible, isFalse);
    expect(controller.tasks, isEmpty);
    expect(remote.calls, isEmpty);
    controller.detach();
  });

  test('轮询加载任务并优先选中待确认任务', () async {
    final remote = _FakeTiangongRemote(
      DevTasksState(
        online: true,
        tasks: [
          const DevTask(id: 't2', status: 'running', messages: []),
          _waitingTask(),
        ],
      ),
    );
    final controller = TiangongController(
      remote: remote,
      usernameProvider: () => tiangongOwnerUsername,
    );
    controller.attach();
    await controller.refresh();
    expect(controller.tasks.length, 2);
    expect(controller.selectedId, 't1');
    expect(controller.online, isTrue);
    expect(controller.current?.isWaiting, isTrue);

    // 授权回复后任务进入 running。
    await controller.reply(
      't1',
      'q1',
      '允许',
      allow: true,
    );
    expect(remote.replies.single['allow'], true);
    expect(remote.replies.single['questionId'], 'q1');
    expect(controller.current?.status, 'running');

    // 新建任务并被选中；新对话清空选中但轮询不自动切回。
    await controller.createTask('新需求');
    expect(controller.selectedId, 'task-new');
    controller.startNewConversation();
    expect(controller.selectedId, isNull);
    await controller.refresh();
    expect(controller.selectedId, isNull);

    controller.detach();
  });

  test('空内容不下发请求，错误提示通过 toast 回调', () async {
    final toasts = <String>[];
    final remote = _FakeTiangongRemote(
      const DevTasksState(online: true, tasks: []),
    );
    final controller = TiangongController(
      remote: remote,
      usernameProvider: () => tiangongOwnerUsername,
      onToast: toasts.add,
    );
    controller.attach();
    await controller.createTask('   ');
    expect(remote.calls, isEmpty);
    expect(toasts, ['请填写内容']);
    controller.detach();
  });

  test('下载试包并拉起系统安装器', () async {
    final toasts = <String>[];
    final bridge = _FakeBridge()..sha = 'a' * 64;
    final engine = _FakeEngine();
    final remote = _FakeTiangongRemote(
      const DevTasksState(online: true, tasks: []),
    );
    final controller = TiangongController(
      remote: remote,
      usernameProvider: () => tiangongOwnerUsername,
      bridge: bridge,
      engine: engine,
      onToast: toasts.add,
    );
    final build = DevBuild(id: 'b1', sha256: 'a' * 64, size: 200);
    await controller.downloadAndInstall(build);
    expect(remote.downloadTarget, '/updates/tiangong-b1.apk');
    expect(bridge.inspected, isTrue);
    expect(bridge.installedPath, '/updates/tiangong-b1.apk');
    expect(toasts, contains('已打开系统安装界面'));
    expect(controller.downloading, isFalse);
  });

  test('无安装权限时跳转授权页，返回后继续安装', () async {
    final bridge = _FakeBridge(installAllowed: false)..sha = 'b' * 64;
    final engine = _FakeEngine();
    final remote = _FakeTiangongRemote(
      const DevTasksState(online: true, tasks: []),
    );
    final controller = TiangongController(
      remote: remote,
      usernameProvider: () => tiangongOwnerUsername,
      bridge: bridge,
      engine: engine,
    );
    final build = DevBuild(id: 'b2', sha256: 'b' * 64, size: 200);
    await controller.downloadAndInstall(build);
    expect(bridge.openedSettings, isTrue);
    expect(bridge.installedPath, isEmpty);

    bridge.installAllowed = true;
    await controller.handleAppResumed();
    expect(bridge.installedPath, '/updates/tiangong-b2.apk');
  });

  test('非法 sha256 或缺少大小不下发下载', () async {
    final toasts = <String>[];
    final remote = _FakeTiangongRemote(
      const DevTasksState(online: true, tasks: []),
    );
    final controller = TiangongController(
      remote: remote,
      usernameProvider: () => tiangongOwnerUsername,
      bridge: _FakeBridge(),
      engine: _FakeEngine(),
      onToast: toasts.add,
    );
    await controller.downloadAndInstall(
      const DevBuild(id: 'b3', sha256: 'oops', size: 10),
    );
    await controller.downloadAndInstall(
      DevBuild(id: 'b4', sha256: 'c' * 64, size: 0),
    );
    expect(remote.calls, isEmpty);
    expect(toasts.length, 2);
  });
}
