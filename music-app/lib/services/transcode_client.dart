import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../models/models.dart';
import 'tunnel_client.dart';

/// Agent `/transcode/prepare` 响应。
class TranscodePrepareResult {
  const TranscodePrepareResult({
    required this.state,
    this.profile = '',
    this.size = 0,
    this.ext = '',
    this.contentType = '',
    this.bitrateKbps = 0,
    this.cached = false,
    this.error = '',
  });

  static const String stateReady = 'ready';
  static const String statePending = 'pending';
  static const String stateNotNeeded = 'not_needed';
  static const String stateUnsupported = 'unsupported';
  static const String stateFailed = 'failed';

  final String state;
  final String profile;
  final int size;
  final String ext;
  final String contentType;
  final int bitrateKbps;
  final bool cached;
  final String error;

  bool get ready => state == stateReady;
  bool get pending => state == statePending;
  bool get unsupported => state == stateUnsupported;

  factory TranscodePrepareResult.fromJson(Map<String, dynamic> json) =>
      TranscodePrepareResult(
        state: (json['state'] ?? '').toString(),
        profile: (json['profile'] ?? '').toString(),
        size: (json['size'] as num?)?.toInt() ?? 0,
        ext: (json['ext'] ?? '').toString(),
        contentType: (json['content_type'] ?? '').toString(),
        bitrateKbps: (json['bitrate_kbps'] as num?)?.toInt() ?? 0,
        cached: json['cached'] == true,
        error: (json['error'] ?? '').toString(),
      );
}

/// Agent `/transcode/status` 中的单个转码档位描述。
class TranscodeProfile {
  const TranscodeProfile({
    required this.name,
    this.ext = '',
    this.contentType = '',
    this.bitrateKbps = 0,
  });

  final String name;
  final String ext;
  final String contentType;
  final int bitrateKbps;

  factory TranscodeProfile.fromJson(Map<String, dynamic> json) =>
      TranscodeProfile(
        name: (json['name'] ?? '').toString(),
        ext: (json['ext'] ?? '').toString(),
        contentType: (json['content_type'] ?? '').toString(),
        bitrateKbps: (json['bitrate_kbps'] as num?)?.toInt() ?? 0,
      );
}

/// Agent `/transcode/status` 响应。
class TranscodeStatus {
  const TranscodeStatus({
    required this.enabled,
    required this.available,
    this.cachedBytes = 0,
    this.cachedCount = 0,
    this.maxBytes = 0,
    this.inflight = 0,
    this.profiles = const [],
  });

  final bool enabled;
  final bool available;
  final int cachedBytes;
  final int cachedCount;
  final int maxBytes;
  final int inflight;
  final List<TranscodeProfile> profiles;

  factory TranscodeStatus.fromJson(Map<String, dynamic> json) {
    final rawProfiles = json['profiles'];
    return TranscodeStatus(
      enabled: json['enabled'] == true,
      available: json['available'] == true,
      cachedBytes: (json['cached_bytes'] as num?)?.toInt() ?? 0,
      cachedCount: (json['cached_count'] as num?)?.toInt() ?? 0,
      maxBytes: (json['max_bytes'] as num?)?.toInt() ?? 0,
      inflight: (json['inflight'] as num?)?.toInt() ?? 0,
      profiles: rawProfiles is List
          ? rawProfiles
              .whereType<Map>()
              .map((e) => TranscodeProfile.fromJson(e.cast<String, dynamic>()))
              .toList()
          : const [],
    );
  }
}

/// 经 P2P 隧道调用本地 music-agent 的按需转码接口：
/// - `POST /transcode/prepare` 触发 / 等待 low 变体转码；
/// - `GET /transcode/status` 查询转码能力与缓存占用。
///
/// 旧版 Agent 没有这些路由（404/405）：一旦确认不支持就短路后续调用，
/// 避免每次起播都多一次失败请求。
class TranscodeClient {
  TranscodeClient(
    this._tunnelProvider, {
    this.defaultProfile = 'low',
  });

  final Future<TunnelClient?> Function() _tunnelProvider;
  final String defaultProfile;

  bool _unsupported = false;
  bool get unsupported => _unsupported;

  static const Duration _tunnelTimeout = Duration(seconds: 5);
  static const Duration _requestTimeout = Duration(seconds: 5);

  Future<TranscodePrepareResult> prepare(
    Track track, {
    String? profile,
    bool wait = true,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (_unsupported) {
      return const TranscodePrepareResult(
        state: TranscodePrepareResult.stateUnsupported,
      );
    }
    final tunnel = await _tunnel();
    if (tunnel == null) {
      return const TranscodePrepareResult(
        state: TranscodePrepareResult.stateFailed,
        error: '本地代理未连接',
      );
    }
    final timeoutMs = timeout.inMilliseconds.clamp(500, 30000);
    final payload = <String, dynamic>{
      'id': track.id,
      'profile': profile ?? defaultProfile,
      'wait': wait,
      'timeout_ms': timeoutMs,
    };
    TunnelResponse resp;
    try {
      resp = await tunnel
          .request(
            'POST',
            '/transcode/prepare',
            headers: const {'content-type': 'application/json'},
            body: Uint8List.fromList(utf8.encode(jsonEncode(payload))),
          )
          .timeout(timeout + const Duration(seconds: 2));
    } catch (e) {
      return TranscodePrepareResult(
        state: TranscodePrepareResult.stateFailed,
        error: e.toString(),
      );
    }
    return _readPrepare(resp);
  }

  Future<TranscodePrepareResult> _readPrepare(TunnelResponse resp) async {
    if (resp.status == 404 || resp.status == 405) {
      _unsupported = true;
      resp.cancel();
      return const TranscodePrepareResult(
        state: TranscodePrepareResult.stateUnsupported,
      );
    }
    if (resp.status != 200) {
      resp.cancel();
      return TranscodePrepareResult(
        state: TranscodePrepareResult.stateFailed,
        error: 'HTTP ${resp.status}',
      );
    }
    try {
      final map = await _readJsonMap(resp).timeout(_requestTimeout);
      if (map == null) {
        return const TranscodePrepareResult(
          state: TranscodePrepareResult.stateFailed,
          error: '响应格式错误',
        );
      }
      final result = TranscodePrepareResult.fromJson(map);
      if (result.state == TranscodePrepareResult.stateUnsupported) {
        _unsupported = true;
      }
      return result;
    } catch (e) {
      resp.cancel();
      return TranscodePrepareResult(
        state: TranscodePrepareResult.stateFailed,
        error: e.toString(),
      );
    }
  }

  Future<TranscodeStatus?> refreshStatus() async {
    if (_unsupported) return null;
    final tunnel = await _tunnel();
    if (tunnel == null) return null;
    TunnelResponse resp;
    try {
      resp = await tunnel.request('GET', '/transcode/status').timeout(
            _requestTimeout,
          );
    } catch (_) {
      return null;
    }
    if (resp.status == 404 || resp.status == 405) {
      _unsupported = true;
      resp.cancel();
      return null;
    }
    if (resp.status != 200) {
      resp.cancel();
      return null;
    }
    try {
      final map = await _readJsonMap(resp).timeout(_requestTimeout);
      if (map == null) return null;
      return TranscodeStatus.fromJson(map);
    } catch (_) {
      resp.cancel();
      return null;
    }
  }

  Future<TunnelClient?> _tunnel() async {
    try {
      final tunnel = await _tunnelProvider().timeout(_tunnelTimeout);
      if (tunnel == null || tunnel.isClosed) return null;
      return tunnel;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> _readJsonMap(TunnelResponse resp) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp.body) {
      builder.add(chunk);
    }
    final text = utf8.decode(builder.takeBytes(), allowMalformed: true).trim();
    if (text.isEmpty) return null;
    final decoded = jsonDecode(text);
    if (decoded is Map) return decoded.cast<String, dynamic>();
    return null;
  }
}
