import 'dart:async';

import '../models/models.dart';

/// 导出到 内部存储/Music/yue 的 Poweramp 全库播放列表文件名（UTF-8 M3U8）。
const String powerampPlaylistFileName = '本地曲库.m3u8';

/// 全库拉取分页大小（服务端单页上限 500）。
const int powerampPlaylistPageSize = 500;

/// 全库拉取并发数：服务端按稳定排序分页，多页并发可把全库拉取从
/// 一分钟级缩短到数秒，避免手机切后台/网络受限时刷新中断。
const int powerampPlaylistFetchConcurrency = 6;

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

/// 曲库轻量指纹：曲目总数 + 首尾曲目 ID。
///
/// 启动/回前台/定时检查时只需两个单条分页请求即可判断曲库是否变化，
/// 未变化则跳过全库重建；旧版本导出的播放列表没有指纹，按需要刷新处理。
String powerampLibraryFingerprint(List<Track> tracks) {
  if (tracks.isEmpty) return '0||';
  return powerampLibraryFingerprintByIds(
    total: tracks.length,
    firstId: tracks.first.id.trim(),
    lastId: tracks.last.id.trim(),
  );
}

String powerampLibraryFingerprintByIds({
  required int total,
  required String firstId,
  required String lastId,
}) =>
    '$total|$firstId|$lastId';

/// 并发拉取全库曲目：先取第一页拿 total，再按稳定 offset 并发抓取其余页。
///
/// - 单页失败会重试（最多 [maxAttempts] 次），单页超时由 fetchPage 控制；
/// - 合并结果时按页序展开并按曲目 ID 去重、跳过空 ID；
/// - [isCanceled] 返回 true（登录会话切换/整体超时）时抛出
///   [PowerampPlaylistException]。
Future<List<Track>> fetchAllTracksForPlaylist({
  required Future<TrackPage> Function(int limit, int offset) fetchPage,
  int pageSize = powerampPlaylistPageSize,
  int concurrency = powerampPlaylistFetchConcurrency,
  int maxAttempts = 3,
  Duration retryDelay = const Duration(milliseconds: 400),
  bool Function()? isCanceled,
}) async {
  final size = pageSize.clamp(1, 500);
  TrackPage first;
  try {
    first = await _fetchPageWithRetry(
      fetchPage: fetchPage,
      limit: size,
      offset: 0,
      maxAttempts: maxAttempts,
      retryDelay: retryDelay,
      isCanceled: isCanceled,
    );
  } catch (e) {
    if (isCanceled?.call() ?? false) {
      throw const PowerampPlaylistException('登录会话已切换，已取消本次导出');
    }
    if (e is PowerampPlaylistException) rethrow;
    throw PowerampPlaylistException('拉取曲库失败：$e');
  }
  if (isCanceled?.call() ?? false) {
    throw const PowerampPlaylistException('登录会话已切换，已取消本次导出');
  }
  final total = first.total > 0
      ? first.total
      : (first.tracks.isEmpty ? 0 : first.tracks.length);
  if (total <= first.tracks.length) {
    return _dedupeTracks(<List<Track>>[first.tracks]);
  }
  final pageCount = (total + size - 1) ~/ size;
  final pages = List<List<Track>?>.filled(pageCount, null);
  pages[0] = first.tracks;
  var nextIndex = 1;
  var failed = false;
  Object? firstError;
  Future<void> worker() async {
    while (true) {
      if (failed || (isCanceled?.call() ?? false)) return;
      final index = nextIndex++;
      if (index >= pageCount) return;
      try {
        final page = await _fetchPageWithRetry(
          fetchPage: fetchPage,
          limit: size,
          offset: index * size,
          maxAttempts: maxAttempts,
          retryDelay: retryDelay,
          isCanceled: isCanceled,
        );
        pages[index] = page.tracks;
      } catch (e) {
        if (!failed) {
          failed = true;
          firstError = e;
        }
        return;
      }
    }
  }
  final workers = List<Future<void>>.generate(
    concurrency.clamp(1, pageCount),
    (_) => worker(),
  );
  await Future.wait(workers);
  if (isCanceled?.call() ?? false) {
    throw const PowerampPlaylistException('登录会话已切换，已取消本次导出');
  }
  if (failed) {
    if (firstError is PowerampPlaylistException) {
      throw firstError!;
    }
    throw PowerampPlaylistException('拉取曲库失败：${firstError ?? '未知错误'}');
  }
  return _dedupeTracks(pages.whereType<List<Track>>());
}

List<Track> _dedupeTracks(Iterable<List<Track>> pages) {
  final seen = <String>{};
  final result = <Track>[];
  for (final page in pages) {
    for (final track in page) {
      final id = track.id.trim();
      if (id.isEmpty) continue;
      if (seen.add(id)) result.add(track);
    }
  }
  return result;
}

Future<TrackPage> _fetchPageWithRetry({
  required Future<TrackPage> Function(int limit, int offset) fetchPage,
  required int limit,
  required int offset,
  required int maxAttempts,
  required Duration retryDelay,
  bool Function()? isCanceled,
}) async {
  Object? lastError;
  final attempts = maxAttempts < 1 ? 1 : maxAttempts;
  for (var attempt = 1; attempt <= attempts; attempt++) {
    if (isCanceled?.call() ?? false) {
      throw const PowerampPlaylistException('登录会话已切换，已取消本次导出');
    }
    try {
      return await fetchPage(limit, offset);
    } catch (e) {
      lastError = e;
      if (attempt < attempts && !(isCanceled?.call() ?? false)) {
        await Future<void>.delayed(retryDelay * attempt);
      }
    }
  }
  throw lastError ?? StateError('拉取曲库失败');
}
