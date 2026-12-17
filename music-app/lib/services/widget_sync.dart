import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_controller.dart';
import 'lyrics_controller.dart';
import 'player_controller.dart';

/// 把当前播放状态同步给 Android 4×1 桌面小部件，并接收小部件按钮指令。
///
/// 方案三：
/// - 仅在结构性变化（标题/歌手/歌词句/播放态/排程变化）或检测到 seek 跳变时推送，
///   取消周期性位置推送，进度由原生 ticker 本地推进；
/// - 随状态下发 `lyric_schedule`（当前句起最多 8 句），原生侧在换句时间点自行刷新；
/// - 通道调用失败时降级为 5 秒慢重试。
/// 非 Android 平台为空实现。
class WidgetSync {
  WidgetSync(this._controller) {
    if (!_supported) return;
    _started = true;
    _channel.setMethodCallHandler(_handleMethodCall);
    _controller.addListener(_onControllerChanged);
    _attachPlayer();
    _attachLyrics();
    _scheduleSync();
    unawaited(_consumePending());
    // 告知原生 Dart handler 已就绪（与 consumePendingControl 同通道 FIFO）。
    unawaited(_invoke('markDartReady'));
  }

  static const MethodChannel _channel =
      MethodChannel('com.localmusic.music_app/widget');
  static const int _seekJumpThresholdMs = 1500;
  static const int _seekCheckIntervalMs = 500;
  static const Duration _retryDelay = Duration(seconds: 5);

  final AppController _controller;
  PlayerController? _watchedPlayer;
  LyricsController? _watchedLyrics;
  Timer? _retryTimer;
  String? _pendingControl;
  Map<String, Object?> _lastState = <String, Object?>{};
  String _lastSignature = '';
  int _lastPushAt = 0;
  bool _started = false;
  bool _disposed = false;
  bool _retryScheduled = false;
  String? _lastStructuralKey;
  int _seekCheckAt = 0;

  bool get _supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  void _attachPlayer() {
    final player = _controller.player;
    if (identical(player, _watchedPlayer)) return;
    _watchedPlayer?.removeListener(_onPlayerChanged);
    _watchedPlayer = player;
    _watchedPlayer?.addListener(_onPlayerChanged);
  }

  void _attachLyrics() {
    final lyrics = _controller.lyrics;
    if (identical(lyrics, _watchedLyrics)) return;
    _watchedLyrics?.removeListener(_onLyricsChanged);
    _watchedLyrics = lyrics;
    _watchedLyrics?.addListener(_onLyricsChanged);
  }

  void _onLyricsChanged() {
    if (_disposed) return;
    _scheduleSync();
  }

  void _onControllerChanged() {
    if (_disposed) return;
    _attachPlayer();
    _attachLyrics();
    if (_pendingControl != null && _controller.player != null) {
      final control = _pendingControl!;
      _pendingControl = null;
      _applyControl(control);
    }
    _scheduleSync();
  }

  /// 结构性字段（曲目/播放态/模式/时长）生成廉价指纹，用于区分换歌等变化
  /// 与每秒约 5 次的纯位置回调。
  String _structuralKeyOf(PlayerController? player) {
    final track = player?.current;
    if (track == null) return '';
    return <Object?>[
      track.id,
      track.ext,
      player!.playing,
      player.mode.name,
      player.duration.inMilliseconds,
    ].join('|');
  }

  void _onPlayerChanged() {
    if (_disposed) return;
    final player = _controller.player;
    final key = _structuralKeyOf(player);
    if (key != _lastStructuralKey) {
      _lastStructuralKey = key;
      _scheduleSync();
      return;
    }
    // 纯位置回调（约 5Hz）：仅节流检查 seek 跳变，不重建整段状态。
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _seekCheckAt < _seekCheckIntervalMs) return;
    _seekCheckAt = now;
    final positionMs = player?.position.inMilliseconds ?? 0;
    final lastPosition = (_lastState['position_ms'] as num?)?.toInt() ?? 0;
    final expected = _lastState['playing'] == true && _lastPushAt > 0
        ? lastPosition + (now - _lastPushAt)
        : lastPosition;
    if ((positionMs - expected).abs() > _seekJumpThresholdMs) {
      _scheduleSync();
    }
  }

  List<Map<String, Object>> _scheduleAt(Duration position) {
    final lyrics = _controller.lyrics;
    if (lyrics == null) return const <Map<String, Object>>[];
    return lyrics.lyricScheduleAt(position);
  }

  Map<String, Object?> _buildState() {
    final player = _controller.player;
    final track = player?.current;
    final hasTrack = track != null;
    final position = player?.position ?? Duration.zero;
    final lyricLine =
        hasTrack ? (_controller.lyrics?.lineTextAt(position) ?? '') : '';
    final schedule =
        hasTrack ? _scheduleAt(position) : const <Map<String, Object>>[];
    return <String, Object?>{
      'has_track': hasTrack,
      'title': hasTrack ? track.displayTitle : '本地曲库',
      'artist': hasTrack ? track.displayArtist : '选择歌曲开始播放',
      'lyric': lyricLine,
      'lyric_schedule': schedule,
      'ext': hasTrack ? track.ext.toUpperCase() : '',
      'playing': hasTrack && (player?.playing ?? false),
      'play_mode': player?.mode.name ?? 'sequential',
      'position_ms': hasTrack ? position.inMilliseconds : 0,
      'duration_ms': hasTrack ? (player?.duration.inMilliseconds ?? 0) : 0,
    };
  }

  String _signatureOf(Map<String, Object?> state) {
    return jsonEncode(<Object?>[
      state['has_track'],
      state['title'],
      state['artist'],
      state['lyric'],
      state['lyric_schedule'],
      state['ext'],
      state['playing'],
      state['play_mode'],
      state['duration_ms'],
    ]);
  }

  void _scheduleSync() {
    if (!_supported || _disposed) return;
    _lastStructuralKey = _structuralKeyOf(_controller.player);
    final state = _buildState();
    final signature = _signatureOf(state);
    if (signature != _lastSignature) {
      _push(state, signature);
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final positionMs = (state['position_ms'] as num?)?.toInt() ?? 0;
    final lastPosition = (_lastState['position_ms'] as num?)?.toInt() ?? 0;
    final expected = _lastState['playing'] == true && _lastPushAt > 0
        ? lastPosition + (now - _lastPushAt)
        : lastPosition;
    if ((positionMs - expected).abs() > _seekJumpThresholdMs) {
      // seek 或播放位置异常跳变：立即刷新基准位置。
      _push(state, signature);
    }
  }

  void _push(Map<String, Object?> state, String signature) {
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryScheduled = false;
    _lastStructuralKey = _structuralKeyOf(_controller.player);
    _lastState = state;
    _lastSignature = signature;
    _lastPushAt = DateTime.now().millisecondsSinceEpoch;
    unawaited(_pushAsync(state));
  }

  Future<void> _pushAsync(Map<String, Object?> state) async {
    final ok = await _invoke('updateState', state);
    if (_disposed || ok) return;
    if (_retryScheduled) return;
    // 原生通道暂不可用：降级为 5 秒慢重试，避免高频失败调用。
    _retryScheduled = true;
    _retryTimer = Timer(_retryDelay, () {
      _retryScheduled = false;
      if (_disposed) return;
      final latest = _buildState();
      _push(latest, _signatureOf(latest));
    });
  }

  Future<bool> _invoke(String method, [Object? args]) async {
    if (!_supported) return true;
    try {
      await _channel.invokeMethod<void>(method, args);
      return true;
    } catch (_) {
      // 原生通道不可用时返回失败，由调用方决定降级策略。
      return false;
    }
  }

  Future<void> _consumePending() async {
    if (!_supported) return;
    // 冷启动时 Dart 可能早于原生桥注册，短暂重试避免丢失小部件点击指令。
    for (var attempt = 0; attempt < 5 && !_disposed; attempt++) {
      try {
        final control =
            await _channel.invokeMethod<String>('consumePendingControl');
        if (_disposed || control == null || control.isEmpty) return;
        _applyControl(control);
        _scheduleSync();
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
  }

  Future<Object?> _handleMethodCall(MethodCall call) async {
    if (call.method == 'onWidgetControl') {
      final arg = call.arguments;
      final control = arg is String ? arg : '';
      if (control.isNotEmpty) {
        _applyControl(control);
        _scheduleSync();
      }
    }
    return null;
  }

  void _applyControl(String control) {
    if (_disposed) return;
    final player = _controller.player;
    if (player == null) {
      _pendingControl = control;
      return;
    }
    switch (control) {
      case 'prev':
        unawaited(player.previous());
        break;
      case 'next':
        unawaited(player.next());
        break;
      case 'toggle':
        if (player.current == null) return;
        unawaited(player.toggle());
        break;
      case 'mode':
        player.cycleMode();
        break;
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    if (_started) {
      _watchedPlayer?.removeListener(_onPlayerChanged);
      _watchedLyrics?.removeListener(_onLyricsChanged);
      _controller.removeListener(_onControllerChanged);
      _channel.setMethodCallHandler(null);
    }
  }
}
