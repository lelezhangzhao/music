/// 应用更新相关的数据模型与异常。
class AppUpdateException implements Exception {
  AppUpdateException(this.message);

  final String message;

  @override
  String toString() => message;
}

class AppPatchInfo {
  const AppPatchInfo({
    required this.fromVersionCode,
    required this.fromApkSha256,
    required this.fromSize,
    required this.toVersionCode,
    required this.url,
    required this.size,
    required this.sha256,
  });

  final int fromVersionCode;
  final String fromApkSha256;
  final int fromSize;
  final int toVersionCode;
  final String url;
  final int size;
  final String sha256;

  factory AppPatchInfo.fromJson(Map<String, dynamic> json) => AppPatchInfo(
        fromVersionCode: (json['from_version_code'] as num?)?.toInt() ?? 0,
        fromApkSha256:
            (json['from_apk_sha256'] ?? '').toString().toLowerCase(),
        fromSize: (json['from_size'] as num?)?.toInt() ?? 0,
        toVersionCode: (json['to_version_code'] as num?)?.toInt() ?? 0,
        url: (json['url'] ?? '').toString(),
        size: (json['size'] as num?)?.toInt() ?? 0,
        sha256: (json['sha256'] ?? '').toString().toLowerCase(),
      );

  Map<String, dynamic> toJson() => {
        'from_version_code': fromVersionCode,
        'from_apk_sha256': fromApkSha256,
        'from_size': fromSize,
        'to_version_code': toVersionCode,
        'url': url,
        'size': size,
        'sha256': sha256,
      };
}

/// 服务端 `/api/v1/app/release/latest` 返回的发布清单。
class AppReleaseInfo {
  const AppReleaseInfo({
    required this.packageName,
    required this.versionCode,
    required this.versionName,
    required this.minSupportedVersionCode,
    required this.mandatory,
    required this.apkUrl,
    required this.apkSha256,
    required this.apkSize,
    required this.signerSha256,
    required this.notes,
    required this.publishedAt,
    required this.patches,
  });

  final String packageName;
  final int versionCode;
  final String versionName;
  final int minSupportedVersionCode;
  final bool mandatory;
  final String apkUrl;
  final String apkSha256;
  final int apkSize;
  final String signerSha256;
  final String notes;
  final String publishedAt;
  final List<AppPatchInfo> patches;

  factory AppReleaseInfo.fromJson(Map<String, dynamic> json) {
    final rawPatches = json['patches'];
    final patches = <AppPatchInfo>[];
    if (rawPatches is List) {
      for (final item in rawPatches) {
        if (item is Map) {
          patches.add(AppPatchInfo.fromJson(item.cast<String, dynamic>()));
        }
      }
    }
    return AppReleaseInfo(
      packageName: (json['package_name'] ?? '').toString(),
      versionCode: (json['version_code'] as num?)?.toInt() ?? 0,
      versionName: (json['version_name'] ?? '').toString(),
      minSupportedVersionCode: (json['min_supported_version_code'] as num?)?.toInt() ?? 1,
      mandatory: json['mandatory'] == true,
      apkUrl: (json['apk_url'] ?? '').toString(),
      apkSha256: (json['apk_sha256'] ?? '').toString().toLowerCase(),
      apkSize: (json['apk_size'] as num?)?.toInt() ?? 0,
      signerSha256: (json['signer_sha256'] ?? '').toString().toLowerCase(),
      notes: (json['notes'] ?? '').toString(),
      publishedAt: (json['published_at'] ?? '').toString(),
      patches: patches,
    );
  }

  Map<String, dynamic> toJson() => {
        'package_name': packageName,
        'version_code': versionCode,
        'version_name': versionName,
        'min_supported_version_code': minSupportedVersionCode,
        'mandatory': mandatory,
        'apk_url': apkUrl,
        'apk_sha256': apkSha256,
        'apk_size': apkSize,
        'signer_sha256': signerSha256,
        'notes': notes,
        'published_at': publishedAt,
        'patches': patches.map((p) => p.toJson()).toList(),
      };

  /// 查找从指定版本升级到当前发布的差分补丁。
  AppPatchInfo? patchFrom({required int fromVersionCode, String? fromApkSha256}) {
    if (fromVersionCode < minSupportedVersionCode) return null;
    if (fromVersionCode >= versionCode) return null;
    final targetSha = (fromApkSha256 ?? '').toLowerCase();
    for (final p in patches) {
      if (p.fromVersionCode != fromVersionCode) continue;
      if (p.toVersionCode != versionCode) continue;
      if (targetSha.isNotEmpty &&
          p.fromApkSha256.isNotEmpty &&
          p.fromApkSha256.toLowerCase() != targetSha) {
        continue;
      }
      return p;
    }
    return null;
  }
}
