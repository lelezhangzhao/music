import '../cache/audio_cache.dart';
import 'poweramp_playlist.dart';

Future<String?> readPowerampPlaylist({
  required AudioCache cache,
  required String rootPath,
}) async =>
    null;

Future<bool> powerampPlaylistFileExists({required String rootPath}) async =>
    false;

Future<PowerampPlaylistResult> writePowerampPlaylist({
  required AudioCache cache,
  required String rootPath,
  required String content,
  required int trackCount,
}) async {
  throw const PowerampPlaylistException('当前平台不支持导出本地播放列表');
}
