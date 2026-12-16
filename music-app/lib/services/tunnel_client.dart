import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'tunnel_protocol.dart';

class TunnelException implements Exception {
  TunnelException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 一次隧道流式请求：收到 `resp` 文本帧后完成，后续二进制帧从 [body] 流出。
class TunnelResponse {
  TunnelResponse({
    required this.streamId,
    required this.status,
    required this.headers,
    required TunnelClient client,
    required TunnelStreamState state,
  })  : _client = client,
        _state = state;

  final int streamId;
  final int status;
  final Map<String, String> headers;
  final TunnelClient _client;
  final TunnelStreamState _state;

  Stream<Uint8List> get body => _state.controller.stream;

  void cancel() => _client._cancelStream(streamId);
}

class TunnelStreamState {
  TunnelStreamState(this.id);

  final int id;
  final Completer<TunnelResponse> head = Completer<TunnelResponse>();
  final StreamController<Uint8List> controller = StreamController<Uint8List>();
}

/// 在 WebRTC DataChannel 上复用多路 HTTP 流的客户端。
///
/// 协议与 music-agent 对齐：
/// - 请求/响应头为文本 JSON：`req` / `req_end` / `resp` / `end` / `error` / `cancel`
/// - 数据为二进制帧：`[stream_id uint32 BE][0x01][payload]`，每帧最大 16KB
/// - 带请求体的 `req` 置 `has_body=true`，随后在同流发送二进制帧，并以 `req_end` 收尾
class TunnelClient {
  RTCDataChannel? _dc;
  final Map<int, TunnelStreamState> _streams = <int, TunnelStreamState>{};
  int _nextStreamId = 1;
  bool _closed = false;

  bool get isClosed => _closed;

  void attach(RTCDataChannel dc) {
    _dc = dc;
    dc.onMessage = _handleMessage;
  }

  Future<TunnelResponse> request(
    String method,
    String path, {
    Map<String, String>? headers,
    Uint8List? body,
  }) {
    final dc = _dc;
    if (_closed || dc == null) {
      return Future<TunnelResponse>.error(TunnelException('隧道未连接'));
    }
    final id = _nextStreamId++;
    if (_nextStreamId > 0x7FFFFFFF) {
      _nextStreamId = 1;
    }
    final state = TunnelStreamState(id);
    _streams[id] = state;
    final hasBody = body != null;
    final payload = <String, dynamic>{
      'type': 'req',
      'stream': id,
      'method': method,
      'path': path,
      if (headers != null && headers.isNotEmpty) 'headers': headers,
      if (hasBody) 'has_body': true,
    };
    final requestText = jsonEncode(payload);
    if (hasBody) {
      unawaited(_sendRequestWithBody(dc, id, requestText, body));
    } else {
      dc.send(RTCDataChannelMessage(requestText)).catchError((Object e) {
        _failStream(id, '发送隧道请求失败: $e');
      });
    }
    return state.head.future;
  }

  Future<void> _sendRequestWithBody(
    RTCDataChannel dc,
    int id,
    String requestText,
    Uint8List body,
  ) async {
    try {
      await dc.send(RTCDataChannelMessage(requestText));
      for (var offset = 0; offset < body.length; offset += TunnelProtocol.maxChunk) {
        final end = offset + TunnelProtocol.maxChunk;
        final chunk = end >= body.length
            ? Uint8List.sublistView(body, offset)
            : Uint8List.sublistView(body, offset, end);
        final frame = TunnelProtocol.encodeData(id, chunk);
        await dc.send(RTCDataChannelMessage.fromBinary(frame));
      }
      await dc.send(RTCDataChannelMessage(
        jsonEncode({'type': 'req_end', 'stream': id}),
      ));
    } catch (e) {
      if (!_streams.containsKey(id)) return;
      _failStream(id, '发送请求体失败: $e');
      if (!_closed) {
        try {
          await dc.send(RTCDataChannelMessage(
            jsonEncode({'type': 'cancel', 'stream': id}),
          ));
        } catch (_) {
          // 连接可能已断开，忽略取消失败。
        }
      }
    }
  }

  void _failStream(int streamId, String message) {
    final state = _streams.remove(streamId);
    if (state == null) return;
    final error = TunnelException(message);
    if (!state.head.isCompleted) {
      state.head.completeError(error);
    } else if (!state.controller.isClosed) {
      state.controller.addError(error);
    }
    if (!state.controller.isClosed) {
      state.controller.close();
    }
  }

  void _cancelStream(int streamId) {
    final state = _streams.remove(streamId);
    if (state == null) return;
    if (!state.head.isCompleted) {
      state.head.completeError(TunnelException('请求已取消'));
    }
    if (!state.controller.isClosed) {
      state.controller.close();
    }
    final dc = _dc;
    if (!_closed && dc != null) {
      final payload = jsonEncode({'type': 'cancel', 'stream': streamId});
      dc.send(RTCDataChannelMessage(payload)).catchError((Object _) {});
    }
  }

  void _handleMessage(RTCDataChannelMessage message) {
    if (_closed) return;
    if (message.isBinary) {
      _handleBinary(message.binary);
    } else {
      _handleText(message.text);
    }
  }

  void _handleBinary(Uint8List data) {
    final frame = TunnelProtocol.decode(data);
    if (frame == null) return;
    if (frame.type != TunnelProtocol.frameData) return;
    final state = _streams[frame.stream];
    if (state == null || state.controller.isClosed) return;
    // 复制一份，解除与底层 DataChannel 接收缓冲区的共享。
    state.controller.add(Uint8List.fromList(frame.payload));
  }

  void _handleText(String text) {
    Map<String, dynamic> map;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return;
      map = decoded.cast<String, dynamic>();
    } catch (_) {
      return;
    }
    final type = (map['type'] ?? '').toString();
    final streamId = (map['stream'] as num?)?.toInt() ?? 0;
    final state = _streams[streamId];
    if (state == null) return;

    switch (type) {
      case 'resp':
        final status = (map['status'] as num?)?.toInt() ?? 200;
        final headers = <String, String>{};
        final rawHeaders = map['headers'];
        if (rawHeaders is Map) {
          rawHeaders.forEach((key, value) {
            headers[key.toString()] = value.toString();
          });
        }
        if (!state.head.isCompleted) {
          state.head.complete(TunnelResponse(
            streamId: streamId,
            status: status,
            headers: headers,
            client: this,
            state: state,
          ));
        }
        break;
      case 'end':
        _streams.remove(streamId);
        if (!state.head.isCompleted) {
          state.head.completeError(TunnelException('流在响应头到达前结束'));
        }
        if (!state.controller.isClosed) {
          state.controller.close();
        }
        break;
      case 'error':
        final message = (map['message'] ?? '隧道错误').toString();
        _streams.remove(streamId);
        if (!state.head.isCompleted) {
          state.head.completeError(TunnelException(message));
        }
        if (!state.controller.isClosed) {
          state.controller.addError(TunnelException(message));
          state.controller.close();
        }
        break;
      default:
        break;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    final states = _streams.values.toList();
    _streams.clear();
    for (final state in states) {
      if (!state.head.isCompleted) {
        state.head.completeError(TunnelException('连接已断开'));
      }
      if (!state.controller.isClosed) {
        state.controller.addError(TunnelException('连接已断开'));
        state.controller.close();
      }
    }
    final dc = _dc;
    _dc = null;
    if (dc != null) {
      dc.onMessage = null;
    }
  }
}
