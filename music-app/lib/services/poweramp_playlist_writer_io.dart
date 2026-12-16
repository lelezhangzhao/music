import 'dart:io';

import '../cache/audio_cache.dart';
import 'poweramp_playlist.dart';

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
