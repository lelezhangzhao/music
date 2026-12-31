import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/app_release.dart';
import '../models/dev_task.dart';
import '../models/models.dart';
import 'update_engine.dart';

class ApiException implements Exception {
  ApiException(this.status, this.code, this.message);

  final int status;
  final String code;
  final String message;

  @override
  String toString() => message.isEmpty ? '请求失败（HTTP $status）' : message;
}

class LoginResult {
  const LoginResult({
    required this.token,
    required this.expiresAt,
    required this.username,
  });

  final String token;
  final int expiresAt;
  final String username;
}

class DailyRecommendResult {
  const DailyRecommendResult({
    required this.date,
    required this.tracks,
    required this.total,
  });

  final String date;
  final List<Track> tracks;
  final int total;
}

/// 用户收藏的服务端读写接口；[ApiClient] 为生产实现，单测可注入假实现。
abstract class FavoritesRemote {
  Future<List<Track>> fetchFavorites({String agentId = ''});

  /// 显式设置收藏状态；[track] 为可选的曲目元数据快照，
  /// 便于曲库重命名/重建后客户端用旧收藏对账映射到新曲目 ID。
  Future<void> setFavorite({
    required String trackId,
    required bool favorite,
    String agentId = '',
    Track? track,
  });
}

/// 天工坊服务端读写接口；[ApiClient] 为生产实现，单测可注入假实现。
abstract class TiangongRemote {
  Future<DevTasksState> devTasks();
  Future<DevTask> devCreate(String text);
  Future<DevTask> devReply(
    String taskId,
    String questionId,
    String text, {
    bool? allow,
  });
  Future<DevTask> devCancel(String taskId);
  Future<DevTask> devContinue(String taskId, String text);
  Future<DevTask> devApprove(String taskId);
  Future<void> devDownloadBuild({
    required DevBuild build,
    required String targetPath,
    required Future<String> Function(String path) sha256Of,
    required void Function(int received, int total) onProgress,
  });
}

class ApiClient implements FavoritesRemote, TiangongRemote {
  ApiClient(String baseUrl) : _baseUrl = _normalize(baseUrl);

  final String _baseUrl;
  String? token;
  final http.Client _http = http.Client();

  String get baseUrl => _baseUrl;

  static String _normalize(String input) {
    var url = input.trim();
    if (url.isEmpty) url = 'http://127.0.0.1:8080';
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'http://$url';
    }
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    return url;
  }

  Uri _uri(String path, [Map<String, dynamic>? query]) {
    final base = Uri.parse(_baseUrl);
    final prefix = base.path.replaceAll(RegExp(r'/+$'), '');
    return base.replace(
      path: '$prefix$path',
      queryParameters: (query == null || query.isEmpty) ? null : query,
    );
  }

  Map<String, String> _headers({bool json = false}) => {
        if (token != null && token!.isNotEmpty) 'Authorization': 'Bearer $token',
        if (json) 'Content-Type': 'application/json',
      };

  Never _throwHttp(http.Response resp) {
    String code = 'http_${resp.statusCode}';
    String message = '请求失败（HTTP ${resp.statusCode}）';
    try {
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is Map) {
        code = (decoded['error'] ?? code).toString();
        final msg = decoded['message'];
        if (msg != null && msg.toString().isNotEmpty) {
          message = msg.toString();
        }
      }
    } catch (_) {
      // 非 JSON 响应，保留默认提示
    }
    throw ApiException(resp.statusCode, code, message);
  }

  Future<Map<String, dynamic>> _decodeMap(http.Response resp) async {
    final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is Map) return decoded.cast<String, dynamic>();
    throw ApiException(resp.statusCode, 'bad_response', '服务器返回了无法解析的数据');
  }

  Future<void> revokeDevice() async {
    final resp = await _http
        .post(_uri('/api/v1/auth/logout'), headers: _headers())
        .timeout(const Duration(seconds: 5));
    if (resp.statusCode != 204 && resp.statusCode != 401) _throwHttp(resp);
  }

  Future<LoginResult> login(String username, String password,
      {bool remember = false}) async {
    final resp = await _http
        .post(
          _uri('/api/v1/auth/login'),
          headers: _headers(json: true),
          body: jsonEncode({
            'username': username,
            'password': password,
            if (remember) 'remember': true,
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    final map = await _decodeMap(resp);
    return LoginResult(
      token: (map['token'] ?? '').toString(),
      expiresAt: (map['expires_at'] as num?)?.toInt() ?? 0,
      username: (map['username'] ?? username).toString(),
    );
  }

  Future<List<AgentStatus>> agents() async {
    final resp = await _http
        .get(_uri('/api/v1/agents'), headers: _headers())
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode != 200) _throwHttp(resp);
    final map = await _decodeMap(resp);
    final raw = map['agents'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => AgentStatus.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  Future<TrackPage> tracks({
    Map<String, dynamic> filterQuery = const {},
    String agentId = '',
    int limit = 60,
    int offset = 0,
  }) async {
    final query = <String, dynamic>{
      ...filterQuery,
      'limit': '$limit',
      'offset': '$offset',
      if (agentId.isNotEmpty) 'agent_id': agentId,
    };
    final resp = await _http
        .get(_uri('/api/v1/library/tracks', query), headers: _headers())
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    final map = await _decodeMap(resp);
    final tracks = (map['tracks'] as List?)
            ?.whereType<Map>()
            .map((e) => Track.fromJson(e.cast<String, dynamic>()))
            .toList() ??
        const <Track>[];
    final agentRaw = map['agent'];
    return TrackPage(
      tracks: tracks,
      total: (map['total'] as num?)?.toInt() ?? tracks.length,
      limit: (map['limit'] as num?)?.toInt() ?? limit,
      offset: (map['offset'] as num?)?.toInt() ?? offset,
      agent: agentRaw is Map
          ? AgentStatus.fromJson(agentRaw.cast<String, dynamic>())
          : null,
    );
  }

  /// 分批翻页拉取当前账号可见的全部曲目（服务端单页上限 500）。
  Future<List<Track>> allTracks({int pageSize = 500}) async {
    final size = pageSize.clamp(1, 500);
    final all = <Track>[];
    var offset = 0;
    while (true) {
      final page = await tracks(limit: size, offset: offset);
      all.addAll(page.tracks);
      if (page.tracks.isEmpty) break;
      offset += page.tracks.length;
      if (page.total > 0 && offset >= page.total) break;
      final effectiveLimit = page.limit > 0 ? page.limit : size;
      if (page.tracks.length < effectiveLimit) break;
      if (offset > 200000) break;
    }
    return all;
  }

  Future<Facets> facets({
    Map<String, dynamic> filterQuery = const {},
    String agentId = '',
  }) async {
    final query = <String, dynamic>{
      ...filterQuery,
      if (agentId.isNotEmpty) 'agent_id': agentId,
    };
    final resp = await _http
        .get(_uri('/api/v1/library/facets', query), headers: _headers())
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    final map = await _decodeMap(resp);
    return Facets.fromJson(map);
  }

  Future<List<ArtistCount>> artists({
    String q = '',
    String letter = '',
    String agentId = '',
    int limit = 0,
  }) async {
    final resp = await _http
        .get(
          _uri('/api/v1/library/artists', {
            if (q.trim().isNotEmpty) 'q': q.trim(),
            if (letter.isNotEmpty) 'letter': letter,
            if (limit > 0) 'limit': '$limit',
            if (agentId.isNotEmpty) 'agent_id': agentId,
          }),
          headers: _headers(),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    final map = await _decodeMap(resp);
    return (map['artists'] as List?)
            ?.whereType<Map>()
            .map((e) => ArtistCount.fromJson(e.cast<String, dynamic>()))
            .toList() ??
        const <ArtistCount>[];
  }

  Future<void> updateTrackTags({
    required List<String> trackIds,
    List<String> add = const [],
    List<String> remove = const [],
    String agentId = '',
  }) async {
    final resp = await _http
        .post(
          _uri('/api/v1/library/tracks/tags'),
          headers: _headers(json: true),
          body: jsonEncode({
            if (agentId.isNotEmpty) 'agent_id': agentId,
            'track_ids': trackIds,
            'add': add,
            'remove': remove,
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
  }

  Future<void> deleteUserTag(String tag, {String agentId = ''}) async {
    final resp = await _http
        .delete(
          _uri('/api/v1/library/tags', {
            'tag': tag,
            if (agentId.isNotEmpty) 'agent_id': agentId,
          }),
          headers: _headers(),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
  }

  @override
  Future<List<Track>> fetchFavorites({String agentId = ''}) async {
    final resp = await _http
        .get(
          _uri('/api/v1/library/favorites', {
            if (agentId.isNotEmpty) 'agent_id': agentId,
          }),
          headers: _headers(),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    final map = await _decodeMap(resp);
    final raw = map['favorites'];
    if (raw is! List) return const <Track>[];
    return raw
        .whereType<Map>()
        .map((e) => Track.fromJson(e.cast<String, dynamic>()))
        .where((t) => t.id.isNotEmpty)
        .toList();
  }

  @override
  Future<void> setFavorite({
    required String trackId,
    required bool favorite,
    String agentId = '',
    Track? track,
  }) async {
    final resp = await _http
        .post(
          _uri('/api/v1/library/favorites'),
          headers: _headers(json: true),
          body: jsonEncode({
            if (agentId.isNotEmpty) 'agent_id': agentId,
            'track_id': trackId,
            'favorite': favorite,
            if (favorite && track != null) 'track': track.toJson(),
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
  }

  Future<ConnectSession> createSession({String agentId = ''}) async {
    final resp = await _http
        .post(
          _uri('/api/v1/connect/session'),
          headers: _headers(json: true),
          body: jsonEncode({if (agentId.isNotEmpty) 'agent_id': agentId}),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    final map = await _decodeMap(resp);
    return ConnectSession.fromJson(map);
  }

  /// 获取最新 App 发布清单（热更新）；服务端尚未发布时返回 null。
  Future<AppReleaseInfo?> latestAppRelease() async {
    final resp = await _http
        .get(_uri('/api/v1/app/release/latest'), headers: _headers())
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode == 404) return null;
    if (resp.statusCode != 200) _throwHttp(resp);
    final map = await _decodeMap(resp);
    return AppReleaseInfo.fromJson(map);
  }

  /// 每日推荐：按 6 维风格画像与近几天已推荐 id 请求当天推荐曲目。
  Future<DailyRecommendResult> dailyRecommend({
    required String date,
    Map<String, dynamic> profile = const {},
    List<String> excludeIds = const [],
    String agentId = '',
    int limit = 30,
  }) async {
    final resp = await _http
        .post(
          _uri('/api/v1/recommend/daily'),
          headers: _headers(json: true),
          body: jsonEncode({
            if (agentId.isNotEmpty) 'agent_id': agentId,
            'date': date,
            'limit': limit,
            'exclude_ids': excludeIds,
            'profile': profile,
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    final map = await _decodeMap(resp);
    final tracks = (map['tracks'] as List?)
            ?.whereType<Map>()
            .map((e) => Track.fromJson(e.cast<String, dynamic>()))
            .toList() ??
        const <Track>[];
    return DailyRecommendResult(
      date: (map['date'] ?? date).toString(),
      tracks: tracks,
      total: (map['total'] as num?)?.toInt() ?? tracks.length,
    );
  }

  /// 把发布清单里的相对 API 路径解析成完整 URL（保留 baseUrl 路径前缀）。
  Uri resolveApiUri(String path) {
    final trimmed = path.trim();
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return Uri.parse(trimmed);
    }
    final normalized = trimmed.startsWith('/') ? trimmed : '/$trimmed';
    final parsed = Uri.parse(normalized);
    return _uri(
      parsed.path,
      parsed.hasQuery ? parsed.queryParameters : null,
    );
  }

  /// 把 server 返回的相对信号路径解析成完整的 ws(s):// 地址。
  String resolveWsUrl(String signalPath) {
    final base = Uri.parse(_baseUrl);
    final scheme = base.scheme == 'https' ? 'wss' : 'ws';
    final prefix = base.path.replaceAll(RegExp(r'/+$'), '');
    final normalized = signalPath.startsWith('/') ? signalPath : '/$signalPath';
    final parsed = Uri.parse(normalized);
    return base
        .replace(
          scheme: scheme,
          path: '$prefix${parsed.path}',
          query: parsed.hasQuery ? parsed.query : null,
        )
        .toString();
  }

  @override
  Future<DevTasksState> devTasks() async {
    final resp = await _http
        .get(_uri('/api/v1/dev/tasks'), headers: _headers())
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    return DevTasksState.fromJson(await _decodeMap(resp));
  }

  @override
  Future<DevTask> devCreate(String text) async {
    final resp = await _http
        .post(
          _uri('/api/v1/dev/tasks'),
          headers: _headers(json: true),
          body: jsonEncode({'text': text}),
        )
        .timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) _throwHttp(resp);
    return DevTask.fromJson(await _decodeMap(resp));
  }

  @override
  Future<DevTask> devReply(
    String taskId,
    String questionId,
    String text, {
    bool? allow,
  }) async {
    final resp = await _http
        .post(
          _uri('/api/v1/dev/tasks/${Uri.encodeComponent(taskId)}/reply'),
          headers: _headers(json: true),
          body: jsonEncode({
            'question_id': questionId,
            'text': text,
            if (allow != null) 'allow': allow,
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    return DevTask.fromJson(await _decodeMap(resp));
  }

  @override
  Future<DevTask> devCancel(String taskId) =>
      _devTaskAction(taskId, 'cancel');

  @override
  Future<DevTask> devApprove(String taskId) =>
      _devTaskAction(taskId, 'approve');

  Future<DevTask> _devTaskAction(String taskId, String action) async {
    final resp = await _http
        .post(
          _uri('/api/v1/dev/tasks/${Uri.encodeComponent(taskId)}/$action'),
          headers: _headers(),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    return DevTask.fromJson(await _decodeMap(resp));
  }

  @override
  Future<DevTask> devContinue(String taskId, String text) async {
    final resp = await _http
        .post(
          _uri('/api/v1/dev/tasks/${Uri.encodeComponent(taskId)}/continue'),
          headers: _headers(json: true),
          body: jsonEncode({'text': text}),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) _throwHttp(resp);
    return DevTask.fromJson(await _decodeMap(resp));
  }

  /// 下载试包到 [targetPath]，校验大小与 SHA-256（失败自动重试一次）。
  @override
  Future<void> devDownloadBuild({
    required DevBuild build,
    required String targetPath,
    required Future<String> Function(String path) sha256Of,
    required void Function(int received, int total) onProgress,
  }) async {
    final engine = createUpdateEngine();
    final url = _uri(
      '/api/v1/dev/builds/${Uri.encodeComponent(build.id)}/download',
    ).toString();
    final tokenValue = token ?? '';
    await engine.download(
      url: url,
      targetPath: targetPath,
      expectedSize: build.size > 0 ? build.size : 1,
      expectedSha256: build.sha256,
      sha256Of: sha256Of,
      onProgress: onProgress,
      headers: {
        if (tokenValue.isNotEmpty) 'Authorization': 'Bearer $tokenValue',
      },
    );
  }

  void close() {
    _http.close();
  }
}
