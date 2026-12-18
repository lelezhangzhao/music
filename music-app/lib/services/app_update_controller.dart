import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_release.dart';
import '../models/release_notes.dart';
import 'api_client.dart';
import 'app_update_bridge.dart';
import 'update_engine.dart';
import 'update_engine_base.dart';

enum AppUpdateStage {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  applying,
  readyToInstall,
  permissionRequired,
  error,
}

/// 应用内热更新控制器：
/// - 每次打开 App 检查一次服务端最新发布清单，同一版本只提醒一次，也可手动检查；
/// - 更新完成后首次打开 App 展示一次当前版本（或跨版本）的 release note；
/// - 优先下载差分补丁并在后台 isolate 中与当前安装包合成新 APK，失败时回退全量下载；
/// - 严格校验大小、SHA-256、包名/版本号与签名后，通过系统安装器覆盖安装。
class AppUpdateController extends ChangeNotifier {
  AppUpdateController({
    SharedPreferences? prefs,
    required String? Function() baseUrlProvider,
    AppUpdateBridge? bridge,
    UpdateEngine? engine,
    Future<AppReleaseInfo?> Function(String baseUrl)? fetchLatestRelease,
    Future<Map<int, String>> Function()? releaseNotesLoader,
  })  : _prefs = prefs,
        _baseUrlProvider = baseUrlProvider,
        bridge = bridge ?? createAppUpdateBridge(),
        _engine = engine ?? createUpdateEngine(),
        _fetchLatestRelease = fetchLatestRelease,
        _releaseNotesLoader = releaseNotesLoader;

  static const _lastCheckKey = 'app_update_last_check_ms';
  static const _cachedReleaseKey = 'app_update_cached_release';
  static const _preparedKey = 'app_update_prepared';
  static const _notifiedVersionKey = 'app_update_notified_version';
  static const _lastRunVersionKey = 'app_update_last_run_version';
  static const _notesShownVersionKey = 'app_update_notes_shown_version';
  static const _diskSlack = 32 * 1024 * 1024;

  final SharedPreferences? _prefs;
  final String? Function() _baseUrlProvider;
  final AppUpdateBridge bridge;
  final UpdateEngine _engine;
  final Future<AppReleaseInfo?> Function(String baseUrl)? _fetchLatestRelease;
  final Future<Map<int, String>> Function()? _releaseNotesLoader;

  AppInfo? current;
  AppReleaseInfo? release;
  AppPatchInfo? patch;
  AppUpdateStage stage = AppUpdateStage.idle;
  String? errorMessage;
  int downloadedBytes = 0;
  int totalBytes = 0;
  bool supported = false;
  bool installerOpened = false;

  Future<void>? _initFuture;
  bool _checking = false;
  bool _working = false;
  bool _installAfterPermission = false;
  bool _disposed = false;
  bool _autoCheckStarted = false;
  int? _pendingUpdateNoticeVersion;
  int? _pendingWhatsNewVersion;
  String _pendingWhatsNewNotes = '';
  Map<int, String> _bundledNotes = const <int, String>{};
  String? _installedSha256;
  String? _readyApkPath;
  int _lastProgressNotifyMs = 0;

  /// 打开 App 发现新版本时待弹出的一次性提醒版本号。
  int? get pendingUpdateNoticeVersion => _pendingUpdateNoticeVersion;

  void clearPendingUpdateNotice() {
    _pendingUpdateNoticeVersion = null;
  }

  /// 更新完成后首次打开需展示的 release note。
  int? get pendingWhatsNewVersion => _pendingWhatsNewVersion;

  String get pendingWhatsNewNotes => _pendingWhatsNewNotes;

  void clearPendingWhatsNew() {
    _pendingWhatsNewVersion = null;
    _pendingWhatsNewNotes = '';
  }

  /// 更新说明优先取发布清单，缺失时回退到安装包内置的 release note。
  String releaseNotes(AppReleaseInfo release) {
    final remote = release.notes.trim();
    if (remote.isNotEmpty) return remote;
    return _bundledNotes[release.versionCode]?.trim() ?? '';
  }

  bool get hasUpdate =>
      supported &&
      current != null &&
      release != null &&
      release!.packageName == current!.packageName &&
      release!.versionCode > current!.versionCode;

  bool get busy =>
      _checking ||
      _working ||
      stage == AppUpdateStage.checking ||
      stage == AppUpdateStage.downloading ||
      stage == AppUpdateStage.applying;

  bool get downloading =>
      stage == AppUpdateStage.downloading || stage == AppUpdateStage.applying;

  double? get progress =>
      totalBytes > 0 ? (downloadedBytes / totalBytes).clamp(0.0, 1.0) : null;

  bool get usingPatch => patch != null;

  int get downloadSize => patch?.size ?? release?.apkSize ?? 0;

  int get fullSize => release?.apkSize ?? 0;

  int get savedBytes {
    final r = release;
    final p = patch;
    if (r == null || p == null || p.size >= r.apkSize) return 0;
    return r.apkSize - p.size;
  }

  bool get readyToInstall => _readyApkPath != null;

  String get currentVersionLabel => current == null
      ? '—'
      : 'v${current!.versionName} (${current!.versionCode})';

  String? get latestVersionLabel => release == null
      ? null
      : 'v${release!.versionName} (${release!.versionCode})';

  Future<void> initialize() => _initFuture ??= _doInitialize();

  Future<void> _doInitialize() async {
    AppInfo? info;
    try {
      info = await bridge.getAppInfo();
    } catch (_) {
      info = null;
    }
    if (info != null && info.versionCode > 0) {
      current = info;
      supported = true;
      await _cleanupForInstalledVersion(info);
      await _prepareReleaseNotes(info);
      _restoreCachedRelease();
      if (release != null) {
        await _restorePrepared();
        stage = _readyApkPath != null
            ? AppUpdateStage.readyToInstall
            : AppUpdateStage.available;
      }
    } else {
      supported = false;
    }
    _notify();
  }

  Future<void> _cleanupForInstalledVersion(AppInfo info) async {
    final preparedRaw = _prefs?.getString(_preparedKey);
    if (preparedRaw != null) {
      try {
        final decoded = jsonDecode(preparedRaw);
        if (decoded is Map) {
          final version = (decoded['version_code'] as num?)?.toInt() ?? 0;
          final path = (decoded['path'] ?? '').toString();
          if (version <= info.versionCode) {
            if (path.isNotEmpty) await _engine.delete(path);
            await _prefs?.remove(_preparedKey);
          }
        }
      } catch (_) {}
    }
    final cachedRaw = _prefs?.getString(_cachedReleaseKey);
    if (cachedRaw != null) {
      try {
        final decoded = jsonDecode(cachedRaw);
        if (decoded is Map) {
          final cached =
              AppReleaseInfo.fromJson(decoded.cast<String, dynamic>());
          if (cached.versionCode <= info.versionCode ||
              cached.packageName != info.packageName) {
            await _prefs?.remove(_cachedReleaseKey);
          }
        }
      } catch (_) {
        await _prefs?.remove(_cachedReleaseKey);
      }
    }
  }

  Future<void> _prepareReleaseNotes(AppInfo info) async {
    Map<int, String> notes;
    try {
      notes =
          await (_releaseNotesLoader?.call() ?? AppReleaseNotes.loadBundled());
    } catch (_) {
      notes = const <int, String>{};
    }
    _bundledNotes = notes;
    final prefs = _prefs;
    if (prefs == null) return;
    final lastRun = prefs.getInt(_lastRunVersionKey) ?? 0;
    final shown = prefs.getInt(_notesShownVersionKey) ?? 0;
    if (lastRun == 0) {
      // 旧版本升级到首个带更新说明的版本时，已有本地偏好视为老用户。
      final hadHistory = prefs.getKeys().any((key) =>
          key == 'server_url' ||
          key == 'token' ||
          key == 'username' ||
          key == _lastCheckKey ||
          key == _cachedReleaseKey ||
          key == _preparedKey);
      if (hadHistory) {
        if (shown < info.versionCode) {
          final text = notes[info.versionCode]?.trim() ?? '';
          if (text.isNotEmpty) {
            _scheduleWhatsNew(info.versionCode, text);
            await prefs.setInt(_notesShownVersionKey, info.versionCode);
          }
        }
      } else {
        await prefs.setInt(_notesShownVersionKey, info.versionCode);
      }
    } else if (info.versionCode > lastRun && info.versionCode > shown) {
      final text = AppReleaseNotes.notesBetween(
        notes,
        fromExclusive: lastRun,
        toInclusive: info.versionCode,
      );
      if (text.isNotEmpty) {
        _scheduleWhatsNew(info.versionCode, text);
        await prefs.setInt(_notesShownVersionKey, info.versionCode);
      }
    }
    if (info.versionCode != lastRun) {
      await prefs.setInt(_lastRunVersionKey, info.versionCode);
    }
  }

  void _scheduleWhatsNew(int versionCode, String notes) {
    _pendingWhatsNewVersion = versionCode;
    _pendingWhatsNewNotes = notes.trim();
  }

  void _restoreCachedRelease() {
    release = null;
    final raw = _prefs?.getString(_cachedReleaseKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final cached = AppReleaseInfo.fromJson(decoded.cast<String, dynamic>());
      final info = current;
      if (info == null) return;
      if (cached.packageName != info.packageName ||
          cached.versionCode <= info.versionCode) {
        return;
      }
      if (cached.signerSha256.isNotEmpty &&
          info.signerSha256.isNotEmpty &&
          cached.signerSha256.toLowerCase() !=
              info.signerSha256.toLowerCase()) {
        return;
      }
      release = cached;
    } catch (_) {
      // 忽略损坏的缓存清单
    }
  }

  Future<void> _restorePrepared() async {
    _readyApkPath = null;
    final r = release;
    final raw = _prefs?.getString(_preparedKey);
    if (r == null || raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final version = (decoded['version_code'] as num?)?.toInt() ?? 0;
      final path = (decoded['path'] ?? '').toString();
      final sha = (decoded['sha256'] ?? '').toString().toLowerCase();
      if (version != r.versionCode ||
          path.isEmpty ||
          sha != r.apkSha256.toLowerCase()) {
        return;
      }
      if (!await _engine.exists(path)) return;
      if (await _engine.length(path) != r.apkSize) return;
      _readyApkPath = path;
    } catch (_) {
      // 忽略无法读取的已准备安装包
    }
  }

  /// 启动后自动检查：每次进程启动检查一次服务端最新发布清单。
  Future<void> autoCheck() async {
    await initialize();
    if (!supported || _checking || _working || _autoCheckStarted) return;
    _autoCheckStarted = true;
    await checkForUpdate(silent: true);
  }

  Future<void> checkForUpdate({bool silent = false}) async {
    await initialize();
    final info = current;
    if (!supported || info == null) return;
    if (_checking || _working) return;
    final base = _baseUrlProvider();
    if (base == null || base.isEmpty) return;

    _checking = true;
    if (!silent) {
      errorMessage = null;
      downloadedBytes = 0;
      totalBytes = 0;
      stage = AppUpdateStage.checking;
      _notify();
    }
    final fetcher = _fetchLatestRelease;
    try {
      AppReleaseInfo? latest;
      if (fetcher != null) {
        latest = await fetcher(base);
      } else {
        final client = ApiClient(base);
        try {
          latest = await client.latestAppRelease();
        } finally {
          client.close();
        }
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      await _prefs?.setInt(_lastCheckKey, now);
      if (latest == null ||
          latest.packageName != info.packageName ||
          latest.versionCode < info.versionCode) {
        await _clearUpToDateState();
        return;
      }
      if (latest.versionCode == info.versionCode) {
        await _maybeScheduleRemoteWhatsNew(info, latest);
        await _clearUpToDateState();
        return;
      }
      if (latest.signerSha256.isNotEmpty &&
          info.signerSha256.isNotEmpty &&
          latest.signerSha256.toLowerCase() !=
              info.signerSha256.toLowerCase()) {
        release = latest;
        patch = null;
        _readyApkPath = null;
        errorMessage = '新版本签名与当前安装包不一致，无法覆盖安装';
        stage = AppUpdateStage.error;
        return;
      }
      release = latest;
      errorMessage = null;
      installerOpened = false;
      await _prefs?.setString(_cachedReleaseKey, jsonEncode(latest.toJson()));
      await _restorePrepared();
      patch = await _selectPatch(latest);
      if (_readyApkPath != null) {
        stage = AppUpdateStage.readyToInstall;
      } else {
        stage = AppUpdateStage.available;
      }
      if (silent) {
        final notified = _prefs?.getInt(_notifiedVersionKey) ?? 0;
        if (latest.versionCode > notified) {
          _pendingUpdateNoticeVersion = latest.versionCode;
          await _prefs?.setInt(_notifiedVersionKey, latest.versionCode);
        }
      }
    } catch (e) {
      if (!silent) {
        errorMessage = _describeError(e);
        stage = AppUpdateStage.error;
      }
    } finally {
      _checking = false;
      _notify();
    }
  }

  Future<void> _clearUpToDateState() async {
    release = null;
    patch = null;
    _readyApkPath = null;
    installerOpened = false;
    errorMessage = null;
    await _prefs?.remove(_cachedReleaseKey);
    await _prefs?.remove(_preparedKey);
    stage = AppUpdateStage.upToDate;
    _pendingUpdateNoticeVersion = null;
  }

  Future<void> _maybeScheduleRemoteWhatsNew(
    AppInfo info,
    AppReleaseInfo latest,
  ) async {
    final remoteNotes = latest.notes.trim();
    if (remoteNotes.isEmpty) return;
    final shown = _prefs?.getInt(_notesShownVersionKey) ?? 0;
    if (shown >= info.versionCode) return;
    _scheduleWhatsNew(info.versionCode, remoteNotes);
    await _prefs?.setInt(_notesShownVersionKey, info.versionCode);
  }

  Future<AppPatchInfo?> _selectPatch(AppReleaseInfo latest) async {
    final info = current;
    if (info == null || latest.patches.isEmpty) return null;
    if (info.versionCode < latest.minSupportedVersionCode) return null;
    final candidate = latest.patchFrom(fromVersionCode: info.versionCode);
    if (candidate == null) return null;
    if (candidate.fromApkSha256.isEmpty) return null;
    try {
      final sha = _installedSha256 ??= await bridge.sha256File(info.sourceDir);
      if (sha.isEmpty) return null;
      if (sha.toLowerCase() != candidate.fromApkSha256.toLowerCase()) {
        return null;
      }
      return candidate;
    } catch (_) {
      return null;
    }
  }

  /// 下载（优先差分）、合成/校验新安装包并拉起系统安装器。
  Future<void> downloadAndInstall() async {
    await initialize();
    if (!supported) return;
    if (_working || _checking) return;
    if (_readyApkPath != null) {
      await installReady();
      return;
    }
    final r = release;
    final info = current;
    if (r == null || info == null || r.versionCode <= info.versionCode) return;

    _working = true;
    errorMessage = null;
    installerOpened = false;
    downloadedBytes = 0;
    totalBytes = 0;
    _notify();

    var prepared = false;
    ApiClient? client;
    try {
      if (r.signerSha256.isNotEmpty &&
          info.signerSha256.isNotEmpty &&
          r.signerSha256.toLowerCase() != info.signerSha256.toLowerCase()) {
        throw AppUpdateException('新版本签名与当前安装包不一致，无法覆盖安装');
      }
      final base = _baseUrlProvider();
      if (base == null || base.isEmpty) {
        throw AppUpdateException('尚未配置服务器地址');
      }
      final updatesDir = info.updatesDir;
      if (updatesDir.isEmpty) {
        throw AppUpdateException('无法获取更新目录');
      }
      client = ApiClient(base);
      await _engine.ensureDir(updatesDir);

      final targetPath = _joinPath(updatesDir, 'app-${r.versionCode}.apk');
      patch ??= await _selectPatch(r);
      final patchSize = patch?.size ?? 0;
      final required = r.apkSize + patchSize + _diskSlack;
      final free = await bridge.getFreeBytes(updatesDir);
      if (free > 0 && free < required) {
        throw AppUpdateException(
          '存储空间不足：需要约 ${_formatBytes(required)}，可用 ${_formatBytes(free)}',
        );
      }
      await _cleanupStaleFiles(updatesDir, r, patch);

      var usedPatch = false;
      final selectedPatch = patch;
      if (selectedPatch != null) {
        try {
          await _applyPatchFlow(
            baseClient: client,
            info: info,
            releaseInfo: r,
            patchInfo: selectedPatch,
            updatesDir: updatesDir,
            targetPath: targetPath,
          );
          usedPatch = true;
        } catch (_) {
          // 差分下载或合成失败：清理残留并回退完整包下载
          await _engine.delete('$targetPath.part');
          patch = null;
        }
      }
      if (!usedPatch) {
        await _downloadFull(
          baseClient: client,
          releaseInfo: r,
          targetPath: targetPath,
        );
      }

      stage = AppUpdateStage.applying;
      totalBytes = r.apkSize;
      downloadedBytes = r.apkSize;
      _notify();
      await _verifyApk(targetPath, r, info);
      _readyApkPath = targetPath;
      await _prefs?.setString(
        _preparedKey,
        jsonEncode({
          'version_code': r.versionCode,
          'path': targetPath,
          'sha256': r.apkSha256,
        }),
      );
      prepared = true;
      stage = AppUpdateStage.readyToInstall;
    } catch (e) {
      errorMessage = _describeError(e);
      stage = AppUpdateStage.error;
    } finally {
      client?.close();
      _working = false;
      _notify();
    }
    if (prepared) {
      await installReady();
    }
  }

  Future<void> _cleanupStaleFiles(
    String updatesDir,
    AppReleaseInfo r,
    AppPatchInfo? selectedPatch,
  ) async {
    final keepPatchPrefix = selectedPatch == null
        ? null
        : 'patch-${r.versionCode}-from-${selectedPatch.fromVersionCode}';
    try {
      final names = await _engine.listFiles(updatesDir);
      for (final name in names) {
        if (!name.startsWith('app-') && !name.startsWith('patch-')) continue;
        if (name == 'app-${r.versionCode}.apk' ||
            name == 'app-${r.versionCode}.apk.part') {
          continue;
        }
        if (keepPatchPrefix != null &&
            (name == '$keepPatchPrefix.patch' ||
                name == '$keepPatchPrefix.patch.part')) {
          continue;
        }
        await _engine.delete(_joinPath(updatesDir, name));
      }
    } catch (_) {
      // 清理失败不影响下载
    }
  }

  Future<void> _applyPatchFlow({
    required ApiClient baseClient,
    required AppInfo info,
    required AppReleaseInfo releaseInfo,
    required AppPatchInfo patchInfo,
    required String updatesDir,
    required String targetPath,
  }) async {
    final patchPath = _joinPath(
      updatesDir,
      'patch-${releaseInfo.versionCode}-from-${patchInfo.fromVersionCode}.patch',
    );
    stage = AppUpdateStage.downloading;
    totalBytes = patchInfo.size;
    downloadedBytes = 0;
    _notify();

    var patchReady = false;
    if (await _engine.exists(patchPath) &&
        await _engine.length(patchPath) == patchInfo.size) {
      try {
        final existingSha = (await bridge.sha256File(patchPath)).toLowerCase();
        if (existingSha == patchInfo.sha256.toLowerCase()) {
          patchReady = true;
          downloadedBytes = patchInfo.size;
          _notify();
        }
      } catch (_) {}
    }
    if (!patchReady) {
      final url = baseClient.resolveApiUri(patchInfo.url).toString();
      await _engine.download(
        url: url,
        targetPath: patchPath,
        expectedSize: patchInfo.size,
        expectedSha256: patchInfo.sha256,
        sha256Of: bridge.sha256File,
        onProgress: _onProgress,
      );
    }

    stage = AppUpdateStage.applying;
    totalBytes = releaseInfo.apkSize;
    downloadedBytes = 0;
    _notify();
    final outPath = '$targetPath.part';
    await _engine.delete(outPath);
    final produced = await _engine.applyPatch(
      oldPath: info.sourceDir,
      patchPath: patchPath,
      outputPath: outPath,
    );
    if (produced != releaseInfo.apkSize) {
      await _engine.delete(outPath);
      throw AppUpdateException('差分补丁生成的文件大小不符');
    }
    final outSha = (await bridge.sha256File(outPath)).toLowerCase();
    if (releaseInfo.apkSha256.isNotEmpty &&
        outSha != releaseInfo.apkSha256.toLowerCase()) {
      await _engine.delete(outPath);
      await _engine.delete(patchPath);
      throw AppUpdateException('差分补丁生成的文件校验失败');
    }
    await _engine.rename(outPath, targetPath);
  }

  Future<void> _downloadFull({
    required ApiClient baseClient,
    required AppReleaseInfo releaseInfo,
    required String targetPath,
  }) async {
    stage = AppUpdateStage.downloading;
    totalBytes = releaseInfo.apkSize;
    downloadedBytes = 0;
    _notify();
    final url = baseClient.resolveApiUri(releaseInfo.apkUrl).toString();
    await _engine.download(
      url: url,
      targetPath: targetPath,
      expectedSize: releaseInfo.apkSize,
      expectedSha256: releaseInfo.apkSha256,
      sha256Of: bridge.sha256File,
      onProgress: _onProgress,
    );
  }

  void _onProgress(int received, int total) {
    downloadedBytes = received;
    if (total > 0) totalBytes = total;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastProgressNotifyMs >= 120) {
      _lastProgressNotifyMs = now;
      _notify();
    }
  }

  Future<void> _verifyApk(
    String path,
    AppReleaseInfo r,
    AppInfo info,
  ) async {
    final length = await _engine.length(path);
    if (length != r.apkSize) {
      await _engine.delete(path);
      throw AppUpdateException('安装包大小校验失败，请重试');
    }
    final sha = (await bridge.sha256File(path)).toLowerCase();
    if (r.apkSha256.isNotEmpty && sha != r.apkSha256.toLowerCase()) {
      await _engine.delete(path);
      throw AppUpdateException('安装包校验失败，请重试');
    }
    final inspected = await bridge.inspectApk(path);
    if (inspected == null) {
      await _engine.delete(path);
      throw AppUpdateException('无法解析下载的安装包');
    }
    if (inspected.packageName != info.packageName) {
      await _engine.delete(path);
      throw AppUpdateException('安装包包名与当前应用不一致');
    }
    if (inspected.versionCode != r.versionCode) {
      await _engine.delete(path);
      throw AppUpdateException('安装包版本与发布清单不一致');
    }
    if (info.signerSha256.isNotEmpty &&
        (inspected.signerSha256.isEmpty ||
            inspected.signerSha256.toLowerCase() !=
                info.signerSha256.toLowerCase())) {
      await _engine.delete(path);
      throw AppUpdateException('安装包签名与当前应用不一致，无法覆盖安装');
    }
  }

  /// 校验已准备好的安装包并拉起系统安装器；权限不足时跳转授权页，返回后自动继续。
  Future<void> installReady() async {
    if (_working) return;
    final r = release;
    final info = current;
    final path = _readyApkPath;
    if (r == null || info == null || path == null) return;
    _working = true;
    try {
      errorMessage = null;
      await _verifyApk(path, r, info);
      final allowed = await bridge.canRequestInstall();
      if (!allowed) {
        _installAfterPermission = true;
        stage = AppUpdateStage.permissionRequired;
        await bridge.openInstallPermissionSettings();
        return;
      }
      _installAfterPermission = false;
      final result = await bridge.installApk(path);
      if (result.ok) {
        installerOpened = true;
        stage = AppUpdateStage.readyToInstall;
      } else if (result.status == 'permission_required') {
        _installAfterPermission = true;
        stage = AppUpdateStage.permissionRequired;
        await bridge.openInstallPermissionSettings();
      } else if (result.status == 'file_not_found') {
        _readyApkPath = null;
        await _prefs?.remove(_preparedKey);
        throw AppUpdateException('安装包已不存在，请重新下载');
      } else {
        throw AppUpdateException(
          result.message?.isNotEmpty == true ? result.message! : '无法打开系统安装界面',
        );
      }
    } catch (e) {
      if (!await _engine.exists(path)) {
        _readyApkPath = null;
        await _prefs?.remove(_preparedKey);
      }
      errorMessage = _describeError(e);
      stage = AppUpdateStage.error;
    } finally {
      _working = false;
      _notify();
    }
  }

  /// 手动请求打开「安装未知应用」授权页（停留在 permissionRequired 状态等待返回）。
  Future<void> openInstallPermissionSettings() async {
    if (!supported) return;
    _installAfterPermission = true;
    if (stage != AppUpdateStage.permissionRequired) {
      stage = AppUpdateStage.permissionRequired;
      _notify();
    }
    try {
      await bridge.openInstallPermissionSettings();
    } catch (_) {}
  }

  /// App 从系统授权页/安装器返回时调用：若已授予安装权限则自动继续安装。
  Future<void> handleAppResumed() async {
    if (!supported) return;
    if (stage != AppUpdateStage.permissionRequired) return;
    bool allowed;
    try {
      allowed = await bridge.canRequestInstall();
    } catch (_) {
      allowed = false;
    }
    if (!allowed) return;
    final shouldInstall = _installAfterPermission;
    _installAfterPermission = false;
    if (shouldInstall) {
      await installReady();
    } else if (stage == AppUpdateStage.permissionRequired) {
      stage = AppUpdateStage.readyToInstall;
      _notify();
    }
  }

  String _describeError(Object e) {
    if (e is AppUpdateException) return e.message;
    if (e is ApiException) return e.message;
    if (e is PlatformException) return e.message ?? e.code;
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

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
