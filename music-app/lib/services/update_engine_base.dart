/// 应用更新所需的文件与下载能力抽象（IO 平台实现见 update_engine_io.dart）。
abstract class UpdateEngine {
  Future<bool> exists(String path);
  Future<int> length(String path);
  Future<void> delete(String path);
  Future<void> ensureDir(String path);
  Future<void> rename(String from, String to);
  Future<List<String>> listFiles(String dir);

  /// 下载文件到 [targetPath]（使用 `targetPath.part` 断点续传），校验大小与 SHA-256 后落盘。
  /// 校验失败时清掉残留重试一次；网络中断时保留 `.part` 以便下次续传。
  Future<void> download({
    required String url,
    required String targetPath,
    required int expectedSize,
    required String expectedSha256,
    required Future<String> Function(String path) sha256Of,
    required void Function(int received, int total) onProgress,
    Map<String, String>? headers,
  });

  /// 在后台 isolate 中把 [patchPath] 应用到 [oldPath]，输出到 [outputPath]，返回输出字节数。
  Future<int> applyPatch({
    required String oldPath,
    required String patchPath,
    required String outputPath,
  });
}
