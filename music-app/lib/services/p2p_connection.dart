import 'dart:async';
import 'dart:convert';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/models.dart';

class P2pException implements Exception {
  P2pException(this.message);

  final String message;

  @override
  String toString() => message;
}

enum LinkMode { unknown, direct, relay }

/// 单次 WebRTC P2P 连接：与本地 music-agent 经云端信令交换 SDP/ICE，
/// 建立 `tunnel` DataChannel 后由 [TunnelClient] 复用。
class P2pConnection {
  P2pConnection({this.onLost});

  /// 连接在建立成功后意外断开时回调（不包含主动 [close]）。
  void Function()? onLost;

  RTCPeerConnection? _pc;
  RTCDataChannel? _dataChannel;
  WebSocketChannel? _signal;
  StreamSubscription<dynamic>? _signalSub;

  final List<RTCIceCandidate> _pendingRemote = <RTCIceCandidate>[];
  bool _remoteDescSet = false;
  bool _opened = false;
  bool _closed = false;
  bool _lostNotified = false;
  Timer? _disconnectTimer;
  Completer<void>? _readyCompleter;

  RTCDataChannel? get dataChannel => _dataChannel;

  bool get isOpen => _opened && !_closed;

  Future<void> establish({
    required ConnectSession session,
    required String wsUrl,
  }) async {
    _readyCompleter = Completer<void>();

    final iceServers = session.iceServers
        .map((s) => s.toRtcConfig())
        .where((m) => (m['urls'] as List?)?.isNotEmpty ?? false)
        .toList();
    final config = <String, dynamic>{
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    };

    RTCPeerConnection? pc;
    try {
      pc = await createPeerConnection(config);
      _pc = pc;

      pc.onIceCandidate = (RTCIceCandidate candidate) {
        if (_closed) return;
        final cand = candidate.candidate;
        if (cand == null || cand.isEmpty) return;
        _sendSignal({
          'type': 'candidate',
          'candidate': {
            'candidate': cand,
            'sdpMid': candidate.sdpMid ?? '0',
            'sdpMLineIndex': candidate.sdpMLineIndex ?? 0,
            if (candidate.usernameFragment != null)
              'usernameFragment': candidate.usernameFragment,
          },
        });
      };

      pc.onConnectionState = (RTCPeerConnectionState state) {
        _handleConnectionState(state);
      };
      pc.onIceConnectionState = (RTCIceConnectionState state) {
        if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
          _failIfPending('ICE 连接失败（NAT 穿透失败）');
          if (_opened) _scheduleLostCheck();
        } else if (state ==
            RTCIceConnectionState.RTCIceConnectionStateConnected) {
          _disconnectTimer?.cancel();
        }
      };

      final dcInit = RTCDataChannelInit()
        ..ordered = true
        ..binaryType = 'binary';
      final dc = await pc.createDataChannel('tunnel', dcInit);
      _dataChannel = dc;
      dc.onDataChannelState = (RTCDataChannelState state) {
        if (_closed) return;
        if (state == RTCDataChannelState.RTCDataChannelOpen) {
          _opened = true;
          if (_readyCompleter != null && !_readyCompleter!.isCompleted) {
            _readyCompleter!.complete();
          }
        } else if (state == RTCDataChannelState.RTCDataChannelClosed ||
            state == RTCDataChannelState.RTCDataChannelClosing) {
          if (_readyCompleter != null && !_readyCompleter!.isCompleted) {
            _readyCompleter!
                .completeError(P2pException('数据通道在建立完成前被关闭'));
          } else {
            _notifyLostOnce();
          }
        }
      };

      final channel = WebSocketChannel.connect(Uri.parse(wsUrl));
      _signal = channel;
      _signalSub = channel.stream.listen(
        _onSignalMessage,
        onDone: _onSignalClosed,
        onError: (Object _) => _onSignalClosed(),
        cancelOnError: true,
      );
      await channel.ready.timeout(const Duration(seconds: 10));

      final offer = await pc.createOffer(<String, dynamic>{});
      await pc.setLocalDescription(offer);
      _sendSignal({
        'type': 'offer',
        'sdp': {'type': 'offer', 'sdp': offer.sdp},
      });

      await _readyCompleter!.future.timeout(
        const Duration(seconds: 25),
        onTimeout: () => throw P2pException('连接超时（ICE 打洞未成功）'),
      );
    } catch (e) {
      await close();
      if (e is P2pException) rethrow;
      throw P2pException('建立 P2P 连接失败: $e');
    }
  }

  void _handleConnectionState(RTCPeerConnectionState state) {
    if (_closed) return;
    switch (state) {
      case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        _disconnectTimer?.cancel();
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
        _failIfPending('WebRTC 连接失败（NAT 穿透失败）');
        if (_opened) _notifyLostOnce();
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
        if (_opened) _scheduleLostCheck();
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
        if (_opened) _notifyLostOnce();
        break;
      default:
        break;
    }
  }

  void _failIfPending(String message) {
    final completer = _readyCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(P2pException(message));
    }
  }

  void _scheduleLostCheck() {
    _disconnectTimer?.cancel();
    _disconnectTimer = Timer(const Duration(seconds: 2), () {
      if (_closed || !_opened) return;
      final state = _pc?.connectionState;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        return;
      }
      _notifyLostOnce();
    });
  }

  void _notifyLostOnce() {
    if (_closed || _lostNotified) return;
    _lostNotified = true;
    final callback = onLost;
    if (callback != null) {
      scheduleMicrotask(callback);
    }
  }

  void _onSignalClosed() {
    if (_closed) return;
    if (!_opened) {
      _failIfPending('信令连接已断开');
    } else {
      _notifyLostOnce();
    }
  }

  void _sendSignal(Map<String, dynamic> msg) {
    if (_closed) return;
    try {
      _signal?.sink.add(jsonEncode(msg));
    } catch (_) {
      // 信令连接已断开时由 onDone 统一处理
    }
  }

  void _onSignalMessage(dynamic raw) {
    if (_closed) return;
    Map<String, dynamic> msg;
    try {
      final decoded = jsonDecode(raw.toString());
      if (decoded is! Map) return;
      msg = decoded.cast<String, dynamic>();
    } catch (_) {
      return;
    }
    final type = (msg['type'] ?? '').toString();
    switch (type) {
      case 'answer':
        final sdp = msg['sdp'];
        if (sdp is Map) {
          final typeStr = (sdp['type'] ?? 'answer').toString();
          final sdpStr = (sdp['sdp'] ?? '').toString();
          if (sdpStr.isNotEmpty) {
            unawaited(_applyAnswer(typeStr, sdpStr));
          }
        }
        break;
      case 'candidate':
        final cand = msg['candidate'];
        if (cand is Map) {
          _handleRemoteCandidate(cand.cast<String, dynamic>());
        }
        break;
      case 'session_ok':
        break;
      case 'bye':
        final reason = (msg['reason'] ?? '').toString();
        _handleRemoteClose(reason.isEmpty ? '本地代理结束了会话' : '本地代理结束了会话（$reason）');
        break;
      case 'peer_offline':
        _handleRemoteClose('本地代理已离线');
        break;
      case 'error':
        _handleRemoteClose((msg['message'] ?? '信令错误').toString());
        break;
      default:
        break;
    }
  }

  Future<void> _applyAnswer(String type, String sdp) async {
    final pc = _pc;
    if (_closed || pc == null) return;
    try {
      await pc.setRemoteDescription(RTCSessionDescription(sdp, type));
      _remoteDescSet = true;
      final pending = List<RTCIceCandidate>.from(_pendingRemote);
      _pendingRemote.clear();
      for (final candidate in pending) {
        try {
          await pc.addCandidate(candidate);
        } catch (_) {
          // 单个候选失败不影响整体连接
        }
      }
    } catch (e) {
      _failIfPending('设置远端 SDP 失败: $e');
      if (_opened) _notifyLostOnce();
    }
  }

  void _handleRemoteCandidate(Map<String, dynamic> cand) {
    final candidateStr = (cand['candidate'] ?? '').toString();
    if (candidateStr.isEmpty) return;
    final sdpMid = (cand['sdpMid'] ?? '0').toString();
    final sdpMLineIndex = (cand['sdpMLineIndex'] as num?)?.toInt() ?? 0;
    final ufrag = cand['usernameFragment']?.toString();
    final candidate = RTCIceCandidate(
      candidateStr,
      sdpMid,
      sdpMLineIndex,
      usernameFragment: ufrag,
    );
    if (!_remoteDescSet) {
      _pendingRemote.add(candidate);
      return;
    }
    final pc = _pc;
    if (pc == null || _closed) return;
    pc.addCandidate(candidate).catchError((Object _) {});
  }

  void _handleRemoteClose(String message) {
    if (_closed) return;
    if (!_opened) {
      _failIfPending(message);
    } else {
      _notifyLostOnce();
    }
  }

  /// 通过 getStats 判断当前选中的候选对是否走了 TURN 中继。
  Future<LinkMode> detectLinkMode() async {
    final pc = _pc;
    if (pc == null) return LinkMode.unknown;
    try {
      final stats = await pc.getStats();
      String? localId;
      String? remoteId;
      for (final report in stats) {
        if (report.type != 'candidate-pair') continue;
        final values = report.values;
        final state = values['state']?.toString();
        final nominated = values['nominated'] == true;
        if (state == 'succeeded' || nominated) {
          localId = values['localCandidateId']?.toString();
          remoteId = values['remoteCandidateId']?.toString();
          if (state == 'succeeded' && nominated) break;
        }
      }
      if (localId == null && remoteId == null) return LinkMode.unknown;
      String? localType;
      String? remoteType;
      for (final report in stats) {
        if (report.type != 'local-candidate' &&
            report.type != 'remote-candidate' &&
            report.type != 'candidate') {
          continue;
        }
        if (report.id == localId) {
          localType = report.values['candidateType']?.toString();
        }
        if (report.id == remoteId) {
          remoteType = report.values['candidateType']?.toString();
        }
      }
      if (localType == null && remoteType == null) return LinkMode.unknown;
      if (localType == 'relay' || remoteType == 'relay') {
        return LinkMode.relay;
      }
      return LinkMode.direct;
    } catch (_) {
      return LinkMode.unknown;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _disconnectTimer?.cancel();
    _disconnectTimer = null;
    final completer = _readyCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(P2pException('连接已关闭'));
    }
    try {
      await _signalSub?.cancel();
    } catch (_) {}
    _signalSub = null;
    try {
      await _signal?.sink.close();
    } catch (_) {}
    _signal = null;
    final dc = _dataChannel;
    _dataChannel = null;
    if (dc != null) {
      try {
        dc.onMessage = null;
        dc.onDataChannelState = null;
      } catch (_) {}
      try {
        await dc.close();
      } catch (_) {}
    }
    final pc = _pc;
    _pc = null;
    if (pc != null) {
      try {
        pc.onIceCandidate = null;
        pc.onConnectionState = null;
        pc.onIceConnectionState = null;
      } catch (_) {}
      try {
        await pc.close();
      } catch (_) {}
      try {
        await pc.dispose();
      } catch (_) {}
    }
  }
}
