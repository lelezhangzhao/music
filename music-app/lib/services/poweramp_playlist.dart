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

/// 规范化流代理基地址（去首尾空白与末尾斜杠）。
String normalizePowerampBaseUrl(String baseUrl) {
  var base = baseUrl.trim();
  while (base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  return base;
}

final RegExp _loopbackStreamBase = RegExp(r'http://127\.0\.0\.1:\d+(?=/stream/)');

/// 提取播放列表内容中第一条本机流代理地址的 base（无则返回 null）。
String? powerampPlaylistBaseOf(String content) {
  final match = _loopbackStreamBase.firstMatch(content);
  return match?.group(0);
}

/// 把播放列表中所有本机流代理地址（`http://127.0.0.1:<port>`）改写为 [newBaseUrl]。
///
/// 返回 null 表示无需改写（内容为空、不含本机流地址或端口已一致）。
String? rewritePowerampPlaylistBase(String content, String newBaseUrl) {
  final base = normalizePowerampBaseUrl(newBaseUrl);
  if (base.isEmpty || content.isEmpty) return null;
  final rewritten = content.replaceAllMapped(
    _loopbackStreamBase,
    (match) => base,
  );
  if (rewritten == content) return null;
  return rewritten;
}

/// 统计播放列表中的曲目条数（`#EXTINF:` 行数）。
int countPowerampPlaylistTracks(String content) {
  var count = 0;
  for (final line in content.split('\n')) {
    if (line.startsWith('#EXTINF:')) count++;
  }
  return count;
}

/// 构建供 Poweramp 导入的全库 M3U8 播放列表。
///
/// 每个条目都指向 App 内置流代理的 `/stream/{id}.{ext}`：命中本地缓存时由
/// 代理直接返回本地文件，未命中时经 P2P 隧道向 music-agent 拉流。
String buildPowerampPlaylist(List<Track> tracks, String baseUrl) {
  final base = normalizePowerampBaseUrl(baseUrl);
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
