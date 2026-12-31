import '../models/app_release.dart';
import 'update_engine_base.dart';

UpdateEngine createUpdateEngine() => const _UnsupportedUpdateEngine();

class _UnsupportedUpdateEngine implements UpdateEngine {
  const _UnsupportedUpdateEngine();

  Never _unsupported() => throw AppUpdateException('当前平台不支持应用内更新');

  @override
  Future<bool> exists(String path) async => false;

  @override
  Future<int> length(String path) async => 0;

  @override
  Future<void> delete(String path) async {}

  @override
  Future<void> ensureDir(String path) async {}

  @override
  Future<void> rename(String from, String to) async => _unsupported();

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
  }) async =>
      _unsupported();

  @override
  Future<int> applyPatch({
    required String oldPath,
    required String patchPath,
    required String outputPath,
  }) async =>
      _unsupported();
}
