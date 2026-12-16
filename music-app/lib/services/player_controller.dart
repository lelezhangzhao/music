import 'dart:async';

import 'package:audioplayers/audioplayers.dart' hide AudioCache;
import 'package:flutter/foundation.dart';

import '../cache/audio_cache.dart';
import '../models/models.dart';
import '../stream/stream_proxy.dart';
import 'connection_manager.dart';

/// 播放队列与播放器状态管理。播放器访问的是流代理地址：
/// 原生端为 `http://127.0.0.1:{port}/stream/{id}`，Web 端为 `/stream/{id}`。
class PlayerController extends ChangeNotifier {
  PlayerController({
    required this.connection,
    required this.proxy,
    required this.proxyReady,
    this.cache,
  }) {
    _posSub = _player.onPositionChanged.listen((p) {
      if (_disposed) return;
      position = p;
      notifyListeners();
    });
    _durSub = _player.onDurationChanged.listen((d) {
      if (_disposed) return;
      if (d > Duration.zero) {
        duration = d;
        notifyListeners();
      }
    });
    _completeSub = _player.onPlayerComplete.listen((_) {
      if (_disposed) return;
      _handleTrackComplete();
    });
    _stateSub = _player.onPlayerStateChanged.listen((state) {
      if (_disposed) return;
      playing = state == PlayerState.playing;
      if (playing) {
        error = null;
      }
      notifyListeners();
    });
  }

  final ConnectionManager connection;
  final StreamProxy proxy;
  final Future<void> proxyReady;
  final AudioCache? cache;

  final AudioPlayer _player = AudioPlayer();

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<void>? _completeSub;
  StreamSubscription<PlayerState>? _stateSub;

  List<Track> queue = <Track>[];
  int queueIndex = -1;
  Track? current;
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  bool playing = false;
  bool loading = false;
  bool muted = false;
  String? error;

  bool _disposed = false;
  int _playSequence = 0;

  double get progress {
    if (duration.inMilliseconds <= 0) return 0;
    final value = position.inMilliseconds / duration.inMilliseconds;
    return value.clamp(0.0, 1.0);
  }

  Future<void> playFrom(List<Track> tracks, int index) async {
    if (tracks.isEmpty || index < 0 || index >= tracks.length) return;
    queue = List<Track>.from(tracks);
    queueIndex = index;
    await _startCurrent();
  }

  Future<void> toggle() async {
    if (current == null) return;
    if (playing) {
      await _player.pause();
      return;
    }
    if (error != null || !_playerHasSource) {
      await _startCurrent();
      return;
    }
    try {
      await _player.resume();
    } catch (e) {
      error = '恢复播放失败：$e';
      notifyListeners();
    }
  }

  bool get _playerHasSource => current != null && error == null;

  Future<void> next() async {
    if (queue.isEmpty) return;
    queueIndex = (queueIndex + 1) % queue.length;
    await _startCurrent();
  }

  Future<void> previous() async {
    if (queue.isEmpty) return;
    if (position > const Duration(seconds: 3)) {
      await seek(Duration.zero);
      return;
    }
    queueIndex = (queueIndex - 1 + queue.length) % queue.length;
    await _startCurrent();
  }

  Future<void> seek(Duration target) async {
    if (current == null) return;
    var clamped = target;
    if (clamped < Duration.zero) clamped = Duration.zero;
    if (duration > Duration.zero && clamped > duration) clamped = duration;
    position = clamped;
    notifyListeners();
    try {
      await _player.seek(clamped);
    } catch (e) {
      error = '跳转失败：$e';
      notifyListeners();
    }
  }

  Future<void> toggleMute() async {
    muted = !muted;
    notifyListeners();
    try {
      await _player.setVolume(muted ? 0 : 1);
    } catch (_) {}
  }

  Future<void> _handleTrackComplete() async {
    if (queue.isEmpty) return;
    if (queueIndex + 1 < queue.length) {
      queueIndex += 1;
      await _startCurrent();
    } else {
      playing = false;
      notifyListeners();
    }
  }

  Future<void> _startCurrent() async {
    if (_disposed || queue.isEmpty) return;
    final track = queue[queueIndex];
    final seq = ++_playSequence;
    current = track;
    cache?.setNowPlaying(track.id);
    error = null;
    loading = true;
    position = Duration.zero;
    duration = track.duration > 0
        ? Duration(milliseconds: (track.duration * 1000).round())
        : Duration.zero;
    notifyListeners();

    try {
      await proxyReady.timeout(const Duration(seconds: 15));
      if (_disposed || seq != _playSequence) return;

      final tunnel = await connection.ensureTunnel();
      if (_disposed || seq != _playSequence) return;
      if (tunnel == null) {
        throw Exception(connection.error ?? '本地代理未连接');
      }

      final url = proxy.streamUrl(track.id);
      await _player.stop();
      if (_disposed || seq != _playSequence) return;
      await _player.play(UrlSource(url));
      if (_disposed || seq != _playSequence) return;
      loading = false;
      notifyListeners();
      // 记录播放次数/时间，并在后台把这首歌缓存到本机（下次直接本地播放）
      cache?.recordPlayback(track, connection.ensureTunnel);
    } catch (e) {
      if (_disposed || seq != _playSequence) return;
      loading = false;
      playing = false;
      error = '播放失败：${_describeError(e)}';
      notifyListeners();
    }
  }

  String _describeError(Object e) {
    final text = e.toString().replaceFirst('Exception: ', '');
    if (text.contains('Service Worker')) return text;
    if (e is TimeoutException) return '等待流代理就绪超时';
    return text;
  }

  @override
  void dispose() {
    _disposed = true;
    _playSequence++;
    _posSub?.cancel();
    _durSub?.cancel();
    _completeSub?.cancel();
    _stateSub?.cancel();
    _player.dispose();
    super.dispose();
  }
}
