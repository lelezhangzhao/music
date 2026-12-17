import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../models/models.dart';
import 'lrc.dart';
import 'lyrics_cache.dart';
import 'lyrics_transport.dart';

export 'lyrics_transport.dart'
    show LyricsHttpResponse, LyricsTransport, TunnelLyricsTransport;

/// 歌词加载状态。
enum LyricsStatus { idle, loading, found, instrumental, notFound, error }

/// 歌词查询结果。
class LyricsFetchResult {
  const LyricsFetchResult({required this.status, this.document});

  final LyricsStatus status;
  final LyricsDocument? document;
}

class LyricsException implements Exception {
  const LyricsException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 通过本地 agent 的 `/lyrics/` 管线加载歌词：
/// - agent 持有唯一的 LRC 解析器与 SQLite 歌词库，响应结构化 `lines`；
/// - App 本地保留二级 JSON 缓存（含 ETag），每个会话首次加载走条件请求（304 复用）；
/// - 支持 `PUT` 手工导入、`DELETE` 重新匹配、`POST /lyrics/batch` 队列预取。
class LyricsRepository {
  LyricsRepository({
    required LyricsTransport transport,
    LyricsCacheStore? store,
  })  : _transport = transport,
        _store = store ?? createLyricsCacheStore();

  static const int _prefetchCooldownMs = 5 * 60 * 1000;
  static const int _prefetchLimit = 20;

  final LyricsTransport _transport;
  final LyricsCacheStore _store;

  final Map<String, LyricsFetchResult> _memory = <String, LyricsFetchResult>{};

  /// 每个曲目最近一次预取尝试的时间戳（毫秒），兼作并发去重与失败冷却。
  final Map<String, int> _prefetchAttemptAt = <String, int>{};
  final Set<String> _prefetched = <String>{};

  /// 加载某首歌的歌词：内存命中直接返回；否则用本地缓存的 ETag 做条件请求，
  /// 304 复用缓存，200 更新缓存；网络/服务异常时回退旧缓存。
  ///
  /// [forceRefresh] 用于用户主动重试/重新匹配：忽略 ETag 让 agent 重新查询。
  Future<LyricsFetchResult> load(Track track, {bool forceRefresh = false}) async {
    final id = track.id;
    if (id.isEmpty) {
      return const LyricsFetchResult(status: LyricsStatus.notFound);
    }
    if (!forceRefresh) {
      final mem = _memory[id];
      if (mem != null) return mem;
    }

    Map<String, dynamic>? cached;
    LyricsFetchResult? stale;
    try {
      cached = await _store.read(id);
      if (cached != null) {
        stale = _resultFromRecord(cached);
      }
    } catch (_) {
      cached = null;
      stale = null;
    }

    final path = forceRefresh
        ? '/lyrics/${Uri.encodeComponent(id)}?refresh=1'
        : '/lyrics/${Uri.encodeComponent(id)}';
    final headers = <String, String>{};
    final etag = (cached?['etag'] ?? '').toString();
    if (!forceRefresh && etag.isNotEmpty) {
      headers['If-None-Match'] = etag;
    }

    try {
      final resp = await _send('GET', path, headers: headers);
      if (resp.status == 304) {
        if (stale != null) {
          _memory[id] = stale;
          return stale;
        }
        // 缓存缺失或损坏却收到 304：退化为无条件强刷一次。
        final retry = await _send(
          'GET',
          '/lyrics/${Uri.encodeComponent(id)}?refresh=1',
        );
        return await _acceptGet(id, retry);
      }
      return await _acceptGet(id, resp);
    } catch (e) {
      if (stale != null) {
        _memory[id] = stale;
        return stale;
      }
      if (e is LyricsException) rethrow;
      throw LyricsException('$e');
    }
  }

  /// 手工导入歌词（LRC 或纯文本），覆盖自动匹配结果直到被清除。
  Future<LyricsFetchResult> importManual(Track track, String raw) async {
    final id = track.id;
    if (id.isEmpty) {
      return const LyricsFetchResult(status: LyricsStatus.notFound);
    }
    final text = raw.trim();
    if (text.isEmpty) {
      throw const LyricsException('歌词内容为空');
    }
    final resp = await _send(
      'PUT',
      '/lyrics/${Uri.encodeComponent(id)}',
      headers: const {'Content-Type': 'text/plain; charset=utf-8'},
      body: Uint8List.fromList(utf8.encode(text)),
    );
    if (resp.status != 200) {
      throw LyricsException(_errorMessage(resp));
    }
    final record = _decodeRecord(resp.body);
    if (record == null) {
      throw const LyricsException('歌词响应格式错误');
    }
    final result = _resultFromRecord(record);
    final stored = _withEtag(record, resp.headers);
    unawaited(_writeCache(id, stored));
    _memory[id] = result;
    return result;
  }

  /// 清除已存歌词（含手工导入）并让 agent 重新匹配。
  Future<LyricsFetchResult> rematch(Track track) async {
    final id = track.id;
    if (id.isEmpty) {
      return const LyricsFetchResult(status: LyricsStatus.notFound);
    }
    _memory.remove(id);
    try {
      await _store.delete(id);
    } catch (_) {}
    final resp = await _send('DELETE', '/lyrics/${Uri.encodeComponent(id)}');
    if (resp.status != 200 && resp.status != 404) {
      throw LyricsException(_errorMessage(resp));
    }
    return load(track, forceRefresh: true);
  }

  /// 队列预取：把即将播放的歌曲交给 agent 预热（缺失的会异步触发查询）。
  Future<void> prefetch(List<Track> tracks) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    _prunePrefetchAttempts(now);
    final ids = <String>[];
    for (final track in tracks) {
      final id = track.id;
      if (id.isEmpty) continue;
      if (_memory.containsKey(id) || _prefetched.contains(id)) continue;
      final last = _prefetchAttemptAt[id];
      if (last != null && now - last < _prefetchCooldownMs) continue;
      _prefetchAttemptAt[id] = now;
      ids.add(id);
      if (ids.length >= _prefetchLimit) break;
    }
    if (ids.isEmpty) return;
    var succeeded = false;
    try {
      final resp = await _send(
        'POST',
        '/lyrics/batch',
        headers: const {'Content-Type': 'application/json; charset=utf-8'},
        body: Uint8List.fromList(utf8.encode(jsonEncode({'ids': ids}))),
      );
      if (resp.status != 200) return;
      final payload = _decodeRecord(resp.body);
      final rawItems = payload?['items'];
      if (rawItems is! Map) return;
      succeeded = true;
      for (final entry in rawItems.entries) {
        final id = entry.key.toString();
        final value = entry.value;
        if (value is! Map) continue;
        final record = value.cast<String, dynamic>();
        final status = (record['status'] ?? '').toString();
        if (status == 'pending' || status.isEmpty) continue;
        try {
          final result = _resultFromRecord(record);
          _memory[id] = result;
          await _writeCache(id, record);
        } catch (_) {
          // 单条预取结果异常时忽略，切换到该歌曲时会重新拉取。
        }
      }
    } catch (_) {
      // 预取是尽力而为，不影响当前播放。
    } finally {
      if (succeeded) {
        for (final id in ids) {
          _prefetched.add(id);
          _prefetchAttemptAt.remove(id);
        }
      }
      // 失败的尝试保留时间戳，冷却期内不再重复请求；成功后由 _prefetched 兜底。
    }
  }

  /// 清理过期或过多的预取尝试记录，避免失败曲目长期堆积。
  void _prunePrefetchAttempts(int now) {
    if (_prefetchAttemptAt.length < 128) return;
    _prefetchAttemptAt.removeWhere(
      (_, startedAt) => now - startedAt >= _prefetchCooldownMs,
    );
    if (_prefetchAttemptAt.length < 256) return;
    final entries = _prefetchAttemptAt.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    for (var i = 0; i < entries.length - 128; i++) {
      _prefetchAttemptAt.remove(entries[i].key);
    }
  }

  Future<LyricsFetchResult> _acceptGet(String id, LyricsHttpResponse resp) async {
    if (resp.status == 404) {
      return const LyricsFetchResult(status: LyricsStatus.notFound);
    }
    if (resp.status != 200) {
      throw LyricsException(_errorMessage(resp));
    }
    final record = _decodeRecord(resp.body);
    if (record == null) {
      throw const LyricsException('歌词响应格式错误');
    }
    final result = _resultFromRecord(record);
    final stored = _withEtag(record, resp.headers);
    unawaited(_writeCache(id, stored));
    _memory[id] = result;
    return result;
  }

  Map<String, dynamic> _withEtag(
    Map<String, dynamic> record,
    Map<String, String> headers,
  ) {
    final stored = <String, dynamic>{...record};
    if ((stored['etag'] ?? '').toString().isEmpty) {
      final headerEtag = _headerValue(headers, 'etag');
      if (headerEtag != null && headerEtag.isNotEmpty) {
        stored['etag'] = headerEtag;
      }
    }
    return stored;
  }

  LyricsFetchResult _resultFromRecord(Map<String, dynamic> record) {
    final status = (record['status'] ?? '').toString();
    switch (status) {
      case 'instrumental':
        return const LyricsFetchResult(status: LyricsStatus.instrumental);
      case 'not_found':
        return const LyricsFetchResult(status: LyricsStatus.notFound);
      case 'error':
        final message = (record['last_error'] ?? '').toString().trim();
        throw LyricsException(message.isEmpty ? '歌词加载失败' : message);
      case 'ok':
        final rawLines = record['lines'];
        final lines = <LyricLine>[];
        if (rawLines is List) {
          for (final item in rawLines) {
            if (item is! Map) continue;
            final text = (item['text'] ?? '').toString();
            if (text.trim().isEmpty) continue;
            final timeMs = (item['time_ms'] as num?)?.toInt() ?? 0;
            lines.add(
              LyricLine(time: Duration(milliseconds: timeMs), text: text),
            );
          }
        }
        if (lines.isEmpty) {
          return const LyricsFetchResult(status: LyricsStatus.notFound);
        }
        return LyricsFetchResult(
          status: LyricsStatus.found,
          document: LyricsDocument(
            lines: lines,
            synced: record['synced'] == true,
          ),
        );
      default:
        return const LyricsFetchResult(status: LyricsStatus.notFound);
    }
  }

  Future<LyricsHttpResponse> _send(
    String method,
    String path, {
    Map<String, String>? headers,
    List<int>? body,
  }) async {
    try {
      return await _transport.send(method, path, headers: headers, body: body);
    } on LyricsException {
      rethrow;
    } on TimeoutException {
      throw const LyricsException('歌词查询超时，请稍后重试');
    } catch (e) {
      throw LyricsException('$e');
    }
  }

  Future<void> _writeCache(String id, Map<String, dynamic> record) async {
    try {
      await _store.write(id, record);
    } catch (_) {
      // 本地缓存写入失败不影响歌词展示。
    }
  }

  Map<String, dynamic>? _decodeRecord(List<int> body) {
    try {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is Map) return decoded.cast<String, dynamic>();
    } catch (_) {}
    return null;
  }

  String? _headerValue(Map<String, String> headers, String name) {
    final target = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == target) return entry.value;
    }
    return null;
  }

  String _errorMessage(LyricsHttpResponse resp) {
    final record = _decodeRecord(resp.body);
    if (record != null) {
      final message = (record['error'] ?? '').toString().trim();
      if (message.isNotEmpty) return message;
    }
    switch (resp.status) {
      case 504:
        return '歌词查询超时，请稍后重试';
      case 429:
        return '歌词服务请求过于频繁，请稍后再试';
      default:
        return '歌词服务异常（${resp.status}）';
    }
  }

  void dispose() {}
}
