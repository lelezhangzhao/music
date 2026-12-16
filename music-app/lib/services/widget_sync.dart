import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_controller.dart';
import 'lyrics_controller.dart';
import 'player_controller.dart';

/// 把当前播放状态同步给 Android 4×1 桌面小部件，并接收小部件按钮指令。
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
  }

  static const MethodChannel _channel =
      MethodChannel('com.localmusic.music_app/widget');

  final AppController _controller;
  PlayerController? _watchedPlayer;
  LyricsController? _watchedLyrics;
  Timer? _throttleTimer;
  String? _pendingControl;
  Map<String, Object?> _lastState = <String, Object?>{};
  int _lastPushAt = 0;
  bool _started = false;
  bool _disposed = false;

  bool get _supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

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

  void _onPlayerChanged() {
    if (_disposed) return;
    _scheduleSync();
  }

  Map<String, Object?> _buildState() {
    final player = _controller.player;
    final track = player?.current;
    final hasTrack = track != null;
    final position = player?.position ?? Duration.zero;
    final lyricLine = hasTrack
        ? (_controller.lyrics?.lineTextAt(position) ?? '')
        : '';
    return <String, Object?>{
      'has_track': hasTrack,
      'title': hasTrack ? track.displayTitle : '本地曲库',
      'artist': hasTrack ? track.displayArtist : '选择歌曲开始播放',
      'lyric': lyricLine,
      'ext': hasTrack ? track.ext.toUpperCase() : '',
      'playing': hasTrack && (player?.playing ?? false),
      'position_ms': hasTrack ? position.inMilliseconds : 0,
      'duration_ms': hasTrack ? (player?.duration.inMilliseconds ?? 0) : 0,
    };
  }

  void _scheduleSync() {
    if (!_supported || _disposed) return;
    final state = _buildState();
    final structural = state['has_track'] != _lastState['has_track'] ||
        state['title'] != _lastState['title'] ||
        state['artist'] != _lastState['artist'] ||
        state['lyric'] != _lastState['lyric'] ||
        state['ext'] != _lastState['ext'] ||
        state['playing'] != _lastState['playing'];
    if (structural) {
      _push(state);
      return;
    }
    final positionChanged = state['position_ms'] != _lastState['position_ms'] ||
        state['duration_ms'] != _lastState['duration_ms'];
    if (!positionChanged) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final elapsed = now - _lastPushAt;
    if (elapsed >= 700) {
      _push(state);
      return;
    }
    _throttleTimer?.cancel();
    _throttleTimer = Timer(Duration(milliseconds: 700 - elapsed), () {
      if (!_disposed) _push(_buildState());
    });
  }

  void _push(Map<String, Object?> state) {
    _throttleTimer?.cancel();
    _throttleTimer = null;
    _lastState = state;
    _lastPushAt = DateTime.now().millisecondsSinceEpoch;
    unawaited(_invoke('updateState', state));
  }

  Future<void> _invoke(String method, [Object? args]) async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod<void>(method, args);
    } catch (_) {
      // 原生通道不可用时忽略（例如引擎尚未挂载）
    }
  }

  Future<void> _consumePending() async {
    if (!_supported) return;
    try {
      final control = await _channel.invokeMethod<String>('consumePendingControl');
      if (_disposed || control == null || control.isEmpty) return;
      _applyControl(control);
    } catch (_) {}
  }

  Future<Object?> _handleMethodCall(MethodCall call) async {
    if (call.method == 'onWidgetControl') {
      final arg = call.arguments;
      final control = arg is String ? arg : '';
      if (control.isNotEmpty) _applyControl(control);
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
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _throttleTimer?.cancel();
    if (_started) {
      _watchedPlayer?.removeListener(_onPlayerChanged);
      _watchedLyrics?.removeListener(_onLyricsChanged);
      _controller.removeListener(_onControllerChanged);
      _channel.setMethodCallHandler(null);
    }
  }
}
