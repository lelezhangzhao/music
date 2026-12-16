import '../models/models.dart';

/// 导出到 内部存储/Music/yue 的 Poweramp 全库播放列表文件名（UTF-8 M3U8）。
const String powerampPlaylistFileName = '本地曲库.m3u8';

class PowerampPlaylistResult {
  const PowerampPlaylistResult({required this.path, required this.trackCount});

  final String path;
  final int trackCount;
}

class PowerampPlaylistException implements Exception {
  const PowerampPlaylistException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 构建供 Poweramp 导入的全库 M3U8 播放列表。
///
/// 每个条目都指向 App 内置流代理的 `/stream/{id}.{ext}`：命中本地缓存时由
/// 代理直接返回本地文件，未命中时经 P2P 隧道向 music-agent 拉流。
String buildPowerampPlaylist(List<Track> tracks, String baseUrl) {
  var base = baseUrl.trim();
  while (base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  final buffer = StringBuffer()
    ..writeln('#EXTM3U')
    ..writeln('#PLAYLIST:本地曲库');
  for (final track in tracks) {
    final id = track.id.trim();
    if (id.isEmpty) continue;
    final title = _singleLine(
      track.title.trim().isEmpty ? '未知曲目' : track.title,
    );
    final artist = _singleLine(track.artist);
    final display = artist.isEmpty || artist == title ? title : '$artist - $title';
    final seconds = track.duration > 0 ? track.duration.round() : -1;
    buffer.writeln('#EXTINF:$seconds,$display');
    final ext = _safeExt(track.ext);
    final suffix = ext.isEmpty ? '' : '.$ext';
    buffer.writeln('$base/stream/${Uri.encodeComponent(id)}$suffix');
  }
  return buffer.toString();
}

String _singleLine(String input) =>
    input.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();

String _safeExt(String ext) =>
    ext.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
