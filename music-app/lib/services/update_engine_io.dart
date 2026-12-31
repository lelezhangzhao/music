import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import '../models/app_release.dart';
import '../update/delta_patcher.dart';
import 'update_engine_base.dart';

UpdateEngine createUpdateEngine() => const _IoUpdateEngine();

class _IoUpdateEngine implements UpdateEngine {
  const _IoUpdateEngine();

  @override
  Future<bool> exists(String path) => File(path).exists();

  @override
  Future<int> length(String path) async {
    final file = File(path);
    if (!await file.exists()) return 0;
    return file.length();
  }

  @override
  Future<void> delete(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 清理失败不影响主流程
    }
  }

  @override
  Future<void> ensureDir(String path) => Directory(path).create(recursive: true);

  @override
  Future<void> rename(String from, String to) async {
    final source = File(from);
    final target = File(to);
    if (await target.exists()) await target.delete();
    await target.parent.create(recursive: true);
    await source.rename(to);
  }

  @override
  Future<List<String>> listFiles(String dir) async {
    final directory = Directory(dir);
    if (!await directory.exists()) return const [];
    final names = <String>[];
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is File) {
          names.add(entity.uri.pathSegments.isNotEmpty
              ? entity.uri.pathSegments.last
              : entity.path.split('/').last);
        }
      }
    } catch (_) {
      // 目录不可读时视为空
    }
    return names;
  }

  @override
  Future<void> download({
    required String url,
    required String targetPath,
    required int expectedSize,
    required String expectedSha256,
    required Future<String> Function(String path) sha256Of,
    required void Function(int received, int total) onProgress,
    Map<String, String>? headers,
  }) async {
    if (expectedSize <= 0) {
      throw AppUpdateException('安装包大小异常');
    }
    final parent = File(targetPath).parent;
    await parent.create(recursive: true);
    final partPath = '$targetPath.part';
    final expected = expectedSha256.toLowerCase();

    Object? lastError;
    for (var attempt = 1; attempt <= 2; attempt++) {
      try {
        await _downloadOnce(
          url: url,
          partPath: partPath,
          expectedSize: expectedSize,
          onProgress: onProgress,
          headers: headers,
        );
        final length = await File(partPath).length();
        if (length != expectedSize) {
          await delete(partPath);
          throw AppUpdateException('下载文件大小不一致（$length / $expectedSize）');
        }
        final sha = (await sha256Of(partPath)).toLowerCase();
        if (expected.isNotEmpty && sha != expected) {
          await delete(partPath);
          throw AppUpdateException('下载文件校验失败，内容可能已损坏');
        }
        await rename(partPath, targetPath);
        return;
      } on AppUpdateException catch (e) {
        lastError = e;
        if (attempt >= 2) rethrow;
      } catch (e) {
        // 网络异常：保留 .part 让下一次重试（或用户再次点击）断点续传
        lastError = e;
        if (attempt >= 2) {
          throw AppUpdateException('下载中断：$e');
        }
      }
    }
    if (lastError is AppUpdateException) throw lastError;
    throw AppUpdateException('下载失败：${lastError ?? '未知错误'}');
  }

  Future<void> _downloadOnce({
    required String url,
    required String partPath,
    required int expectedSize,
    required void Function(int received, int total) onProgress,
    Map<String, String>? headers,
  }) async {
    final part = File(partPath);
    var existing = await part.exists() ? await part.length() : 0;
    if (existing > expectedSize) {
      await delete(partPath);
      existing = 0;
    }
    if (existing == expectedSize) {
      onProgress(existing, expectedSize);
      return;
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 30);
    RandomAccessFile? raf;
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.followRedirects = true;
      request.maxRedirects = 5;
      headers?.forEach((key, value) => request.headers.set(key, value));
      if (existing > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
      }
      final response = await request.close();
      var total = expectedSize;
      var received = 0;
      if (response.statusCode == HttpStatus.partialContent && existing > 0) {
        final contentRange = response.headers.value(HttpHeaders.contentRangeHeader);
        if (contentRange != null && !contentRange.startsWith('bytes $existing-')) {
          await response.drain<void>();
          throw AppUpdateException('服务器断点续传范围不匹配');
        }
        raf = await part.open(mode: FileMode.append);
        received = existing;
      } else if (response.statusCode == HttpStatus.ok) {
        raf = await part.open(mode: FileMode.write);
        received = 0;
        final length = response.contentLength;
        if (length > 0) total = length;
      } else if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          existing == expectedSize) {
        await response.drain<void>();
        onProgress(existing, expectedSize);
        return;
      } else {
        await response.drain<void>();
        throw AppUpdateException('下载失败（HTTP ${response.statusCode}）');
      }
      onProgress(received, total > 0 ? total : expectedSize);
      await for (final chunk in response) {
        raf.writeFromSync(chunk);
        received += chunk.length;
        onProgress(received, total > 0 ? total : received);
      }
      await raf.close();
      raf = null;
    } finally {
      if (raf != null) {
        try {
          await raf.close();
        } catch (_) {}
      }
      client.close(force: true);
    }
  }

  @override
  Future<int> applyPatch({
    required String oldPath,
    required String patchPath,
    required String outputPath,
  }) {
    return Isolate.run(
      () => applyDeltaSync(
        oldPath: oldPath,
        patchPath: patchPath,
        outputPath: outputPath,
      ),
    );
  }
}
