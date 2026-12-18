import 'dart:io';

import '../cache/audio_cache.dart';
import 'poweramp_playlist.dart';

/// 读取已导出的播放列表内容；不存在或不可读时返回 null。
Future<String?> readPowerampPlaylist({
  required AudioCache cache,
  required String rootPath,
}) async {
  try {
    final file = File('$rootPath/$powerampPlaylistFileName');
    if (!await file.exists()) return null;
    return await file.readAsString();
  } catch (_) {
    return null;
  }
}

/// 已导出的播放列表文件是否存在（兼容 pref 丢失的历史安装）。
Future<bool> powerampPlaylistFileExists({required String rootPath}) async {
  try {
    return await File('$rootPath/$powerampPlaylistFileName').exists();
  } catch (_) {
    return false;
  }
}

/// 把全库播放列表原子写入公共目录，并通知系统媒体库扫描。
Future<PowerampPlaylistResult> writePowerampPlaylist({
  required AudioCache cache,
  required String rootPath,
  required String content,
  required int trackCount,
}) async {
  final path = '$rootPath/$powerampPlaylistFileName';
  final tmp = File('$path.tmp');
  try {
    await tmp.writeAsString(content, flush: true);
    await tmp.rename(path);
  } catch (_) {
    try {
      if (await tmp.exists()) await tmp.delete();
    } catch (_) {}
    rethrow;
  }
  await cache.scanMediaFiles([path]);
  return PowerampPlaylistResult(path: path, trackCount: trackCount);
}
