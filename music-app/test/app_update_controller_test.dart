import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/app_release.dart';
import 'package:music_app/models/release_notes.dart';
import 'package:music_app/services/app_update_bridge.dart';
import 'package:music_app/services/app_update_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

AppInfo _info(int versionCode, {String versionName = '0.2.20'}) => AppInfo(
      packageName: 'com.localmusic.music_app',
      versionCode: versionCode,
      versionName: versionName,
      sourceDir: '/data/app/base.apk',
      updatesDir: '/data/user/0/com.localmusic.music_app/files/updates',
      signerSha256: '',
    );

AppReleaseInfo _release(
  int versionCode, {
  String versionName = '0.2.21',
  String notes = '',
}) =>
    AppReleaseInfo(
      packageName: 'com.localmusic.music_app',
      versionCode: versionCode,
      versionName: versionName,
      minSupportedVersionCode: 1,
      mandatory: false,
      apkUrl: '/api/v1/app/release/files/app-$versionCode.apk',
      apkSha256: '',
      apkSize: 1,
      signerSha256: '',
      notes: notes,
      publishedAt: '2026-12-18T00:00:00Z',
      patches: const <AppPatchInfo>[],
    );

class _FakeAppUpdateBridge implements AppUpdateBridge {
  _FakeAppUpdateBridge(this.info);

  final AppInfo info;

  @override
  Future<AppInfo?> getAppInfo() async => info;

  @override
  Future<String> sha256File(String path) async => '';

  @override
  Future<ApkInspection?> inspectApk(String path) async => null;

  @override
  Future<bool> canRequestInstall() async => false;

  @override
  Future<bool> openInstallPermissionSettings() async => false;

  @override
  Future<InstallLaunchResult> installApk(String path) async =>
      const InstallLaunchResult(ok: false, status: 'not_supported');

  @override
  Future<int> getFreeBytes(String path) async => 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('安装包内置 release note 资产包含当前发版版本', () async {
    final notes = await AppReleaseNotes.loadBundled();
    expect(notes[23], isNotEmpty);
    expect(notes[24], isNotEmpty);
  });

  test('内置 release note 解析与跨版本汇总', () {
    final notes = AppReleaseNotes.parse('''
{
  "22": " 版本 22 说明 ",
  "23": "版本 23 说明",
  "bad": "忽略",
  "24": "   "
}''');
    expect(notes, {22: '版本 22 说明', 23: '版本 23 说明'});
    expect(
      AppReleaseNotes.notesBetween(notes, fromExclusive: 22, toInclusive: 23),
      '版本 23 说明',
    );
    expect(
      AppReleaseNotes.notesBetween(notes, fromExclusive: 21, toInclusive: 23),
      'v22\n版本 22 说明\n\nv23\n版本 23 说明',
    );
    expect(
      AppReleaseNotes.notesBetween(notes, fromExclusive: 23, toInclusive: 24),
      '',
    );
  });

  test('打开 App 发现新版本只提醒一次，出现更新版本后再提醒', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'https://music.example.test',
    });
    final prefs = await SharedPreferences.getInstance();
    var fetchCount = 0;
    final controller = AppUpdateController(
      prefs: prefs,
      baseUrlProvider: () => 'https://music.example.test',
      bridge: _FakeAppUpdateBridge(_info(22)),
      releaseNotesLoader: () async => const <int, String>{},
      fetchLatestRelease: (_) async {
        fetchCount++;
        if (fetchCount == 1) return _release(23, notes: '修复若干问题');
        if (fetchCount == 2) return _release(23, notes: '修复若干问题');
        return _release(24, notes: '新增功能');
      },
    );
    addTearDown(controller.dispose);

    await controller.autoCheck();
    expect(controller.hasUpdate, isTrue);
    expect(controller.pendingUpdateNoticeVersion, 23);
    expect(controller.releaseNotes(controller.release!), '修复若干问题');

    // 同一次进程启动内 autoCheck 不重复请求
    await controller.autoCheck();
    expect(fetchCount, 1);

    controller.clearPendingUpdateNotice();
    await controller.checkForUpdate(silent: true);
    expect(controller.pendingUpdateNoticeVersion, isNull);

    await controller.checkForUpdate(silent: true);
    expect(controller.pendingUpdateNoticeVersion, 24);
    expect(controller.releaseNotes(controller.release!), '新增功能');
  });

  test('同一版本跨进程重启后不会重复弹出更新提醒', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'https://music.example.test',
    });
    final prefs = await SharedPreferences.getInstance();
    final first = AppUpdateController(
      prefs: prefs,
      baseUrlProvider: () => 'https://music.example.test',
      bridge: _FakeAppUpdateBridge(_info(22)),
      releaseNotesLoader: () async => const <int, String>{},
      fetchLatestRelease: (_) async => _release(23, notes: '说明'),
    );
    addTearDown(first.dispose);
    await first.autoCheck();
    expect(first.pendingUpdateNoticeVersion, 23);

    final second = AppUpdateController(
      prefs: prefs,
      baseUrlProvider: () => 'https://music.example.test',
      bridge: _FakeAppUpdateBridge(_info(22)),
      releaseNotesLoader: () async => const <int, String>{},
      fetchLatestRelease: (_) async => _release(23, notes: '说明'),
    );
    addTearDown(second.dispose);
    await second.autoCheck();
    expect(second.pendingUpdateNoticeVersion, isNull);
  });

  test('更新后首次打开展示一次 release note', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'https://music.example.test',
      'app_update_last_run_version': 22,
    });
    final prefs = await SharedPreferences.getInstance();
    final first = AppUpdateController(
      prefs: prefs,
      baseUrlProvider: () => 'https://music.example.test',
      bridge: _FakeAppUpdateBridge(_info(23, versionName: '0.2.21')),
      releaseNotesLoader: () async => {23: '1. 新功能\n2. 修复问题'},
    );
    addTearDown(first.dispose);
    await first.initialize();
    expect(first.pendingWhatsNewVersion, 23);
    expect(first.pendingWhatsNewNotes, '1. 新功能\n2. 修复问题');
    first.clearPendingWhatsNew();

    final second = AppUpdateController(
      prefs: prefs,
      baseUrlProvider: () => 'https://music.example.test',
      bridge: _FakeAppUpdateBridge(_info(23, versionName: '0.2.21')),
      releaseNotesLoader: () async => {23: '1. 新功能\n2. 修复问题'},
    );
    addTearDown(second.dispose);
    await second.initialize();
    expect(second.pendingWhatsNewVersion, isNull);
  });

  test('旧版本升级到首个带 Release Note 的版本展示一次，全新安装不展示', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'https://music.example.test',
    });
    final upgradePrefs = await SharedPreferences.getInstance();
    final upgraded = AppUpdateController(
      prefs: upgradePrefs,
      baseUrlProvider: () => 'https://music.example.test',
      bridge: _FakeAppUpdateBridge(_info(23)),
      releaseNotesLoader: () async => {23: '当前版本说明'},
    );
    addTearDown(upgraded.dispose);
    await upgraded.initialize();
    expect(upgraded.pendingWhatsNewVersion, 23);
    expect(upgraded.pendingWhatsNewNotes, '当前版本说明');

    SharedPreferences.setMockInitialValues(<String, Object>{});
    final freshPrefs = await SharedPreferences.getInstance();
    final fresh = AppUpdateController(
      prefs: freshPrefs,
      baseUrlProvider: () => 'https://music.example.test',
      bridge: _FakeAppUpdateBridge(_info(23)),
      releaseNotesLoader: () async => {23: '当前版本说明'},
    );
    addTearDown(fresh.dispose);
    await fresh.initialize();
    expect(fresh.pendingWhatsNewVersion, isNull);
  });

  test('内置说明缺失时使用服务端发布清单的 release note 补展示一次', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'https://music.example.test',
      'app_update_last_run_version': 22,
    });
    final prefs = await SharedPreferences.getInstance();
    final controller = AppUpdateController(
      prefs: prefs,
      baseUrlProvider: () => 'https://music.example.test',
      bridge: _FakeAppUpdateBridge(_info(23)),
      releaseNotesLoader: () async => const <int, String>{},
      fetchLatestRelease: (_) async => _release(23, notes: '服务端说明'),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(controller.pendingWhatsNewVersion, isNull);

    await controller.autoCheck();
    expect(controller.pendingWhatsNewVersion, 23);
    expect(controller.pendingWhatsNewNotes, '服务端说明');
    controller.clearPendingWhatsNew();

    await controller.checkForUpdate(silent: true);
    expect(controller.pendingWhatsNewVersion, isNull);
  });

  test('releaseNotes 优先使用服务端说明，缺失时回退内置说明', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    final controller = AppUpdateController(
      prefs: prefs,
      baseUrlProvider: () => 'https://music.example.test',
      bridge: _FakeAppUpdateBridge(_info(22)),
      releaseNotesLoader: () async => {23: '内置说明'},
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(controller.releaseNotes(_release(23, notes: '服务端说明')), '服务端说明');
    expect(controller.releaseNotes(_release(23)), '内置说明');
  });
}
