import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/app_release.dart';

/// 当前安装包信息（由 Android 原生侧读取）。
class AppInfo {
  const AppInfo({
    required this.packageName,
    required this.versionCode,
    required this.versionName,
    required this.sourceDir,
    required this.updatesDir,
    required this.signerSha256,
  });

  final String packageName;
  final int versionCode;
  final String versionName;
  final String sourceDir;
  final String updatesDir;
  final String signerSha256;

  factory AppInfo.fromMap(Map<Object?, Object?> map) => AppInfo(
        packageName: (map['package_name'] ?? '').toString(),
        versionCode: (map['version_code'] as num?)?.toInt() ?? 0,
        versionName: (map['version_name'] ?? '').toString(),
        sourceDir: (map['source_dir'] ?? '').toString(),
        updatesDir: (map['updates_dir'] ?? '').toString(),
        signerSha256: (map['signer_sha256'] ?? '').toString().toLowerCase(),
      );
}

/// 待安装 APK 的解析信息。
class ApkInspection {
  const ApkInspection({
    required this.packageName,
    required this.versionCode,
    required this.versionName,
    required this.signerSha256,
  });

  final String packageName;
  final int versionCode;
  final String versionName;
  final String signerSha256;

  factory ApkInspection.fromMap(Map<Object?, Object?> map) => ApkInspection(
        packageName: (map['package_name'] ?? '').toString(),
        versionCode: (map['version_code'] as num?)?.toInt() ?? 0,
        versionName: (map['version_name'] ?? '').toString(),
        signerSha256: (map['signer_sha256'] ?? '').toString().toLowerCase(),
      );
}

class InstallLaunchResult {
  const InstallLaunchResult({
    required this.ok,
    required this.status,
    this.message,
  });

  final bool ok;
  final String status;
  final String? message;
}

/// 应用更新原生能力抽象（Android 走 MethodChannel，其它平台不支持）。
abstract class AppUpdateBridge {
  Future<AppInfo?> getAppInfo();
  Future<String> sha256File(String path);
  Future<ApkInspection?> inspectApk(String path);
  Future<bool> canRequestInstall();
  Future<bool> openInstallPermissionSettings();
  Future<InstallLaunchResult> installApk(String path);
  Future<int> getFreeBytes(String path);
}

AppUpdateBridge createAppUpdateBridge() {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    return const _MethodChannelAppUpdateBridge();
  }
  return const _UnsupportedAppUpdateBridge();
}

class _MethodChannelAppUpdateBridge implements AppUpdateBridge {
  const _MethodChannelAppUpdateBridge();

  static const MethodChannel _channel =
      MethodChannel('com.localmusic.music_app/update');

  @override
  Future<AppInfo?> getAppInfo() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('getAppInfo');
      if (raw == null) return null;
      final info = AppInfo.fromMap(raw);
      if (info.versionCode <= 0 || info.packageName.isEmpty) return null;
      return info;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<String> sha256File(String path) async {
    try {
      final value = await _channel.invokeMethod<String>('sha256File', {'path': path});
      return (value ?? '').toLowerCase();
    } on MissingPluginException {
      throw AppUpdateException('当前平台不支持应用内更新');
    } on PlatformException catch (e) {
      throw AppUpdateException(e.message ?? '计算文件校验失败');
    }
  }

  @override
  Future<ApkInspection?> inspectApk(String path) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'inspectApk',
        {'path': path},
      );
      if (raw == null) return null;
      return ApkInspection.fromMap(raw);
    } on MissingPluginException {
      throw AppUpdateException('当前平台不支持应用内更新');
    } on PlatformException catch (e) {
      throw AppUpdateException(e.message ?? '解析安装包失败');
    }
  }

  @override
  Future<bool> canRequestInstall() async {
    try {
      return await _channel.invokeMethod<bool>('canRequestInstall') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> openInstallPermissionSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openInstallPermissionSettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<InstallLaunchResult> installApk(String path) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'installApk',
        {'path': path},
      );
      if (raw == null) {
        return const InstallLaunchResult(
          ok: false,
          status: 'error',
          message: '系统未返回安装结果',
        );
      }
      return InstallLaunchResult(
        ok: raw['ok'] == true,
        status: (raw['status'] ?? 'error').toString(),
        message: raw['message']?.toString(),
      );
    } on MissingPluginException {
      throw AppUpdateException('当前平台不支持应用内更新');
    } on PlatformException catch (e) {
      throw AppUpdateException(e.message ?? '无法打开系统安装界面');
    }
  }

  @override
  Future<int> getFreeBytes(String path) async {
    try {
      final value = await _channel.invokeMethod<num>('getFreeBytes', {'path': path});
      return value?.toInt() ?? 0;
    } on MissingPluginException {
      return 0;
    } on PlatformException {
      return 0;
    }
  }
}

class _UnsupportedAppUpdateBridge implements AppUpdateBridge {
  const _UnsupportedAppUpdateBridge();

  @override
  Future<AppInfo?> getAppInfo() async => null;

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
