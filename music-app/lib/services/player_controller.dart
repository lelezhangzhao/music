import 'dart:async';
import 'dart:convert';

import 'package:audioplayers/audioplayers.dart' hide AudioCache;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cache/audio_cache.dart';
import '../models/models.dart';
import '../stream/stream_proxy.dart';
import 'bluetooth_autoplay.dart';
import 'connection_manager.dart';
import 'play_queue.dart';
import 'playback_fader.dart';
import 'playback_history.dart';
import 'playback_volume.dart';

/// 播放队列与播放器状态管理。播放器访问的是流代理地址：
/// 原生端为 `http://127.0.0.1:{port}/stream/{id}`，Web 端为 `/stream/{id}`。
class PlayerController extends ChangeNotifier implements BluetoothPlaybackTarget {
  PlayerController({
    required this.connection,
    required this.proxy,
    required this.proxyReady,
    this.cache,
    this.history,
    SharedPreferences? prefs,
    String? snapshotKey,
    PlaybackMode initialMode = PlaybackMode.sequential,
  })  : _prefs = prefs,
        _snapshotKey = snapshotKey,
        _queue = PlaybackQueue(mode: initialMode),
        _volumeState = PlaybackVolume(
          initialPercent: prefs?.getInt(_volumePrefsKey) ?? 100,
          lastAudiblePercent: prefs?.getInt(_lastAudiblePrefsKey) ?? 100,
        ) {
    _fader = PlaybackFader(
      applyVolume: (volume) => _player.setVolume(volume),
    );
    _fader.reset(_volumeState.gain);
    _restoreSnapshot();
    _posSub = _player.onPositionChanged.listen((p) {
      if (_disposed) return;
      position = p;
      // 播放中按固定步进落盘进度，避免进程被系统/安装更新直接杀掉时
      // 只能恢复到上次暂停或起播时的位置。
      if (playing &&
          (p.inMilliseconds - _lastPersistedPositionMs).abs() >=
              _positionPersistStepMs) {
        _persistSnapshotNow();
      }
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
      final wasPlaying = playing;
      playing = state == PlayerState.playing;
      if (playing) {
        error = null;
      }
      if (wasPlaying != playing) {
        _schedulePersist();
      }
      notifyListeners();
    });
  }

  static const int _maxPersistedQueue = 300;
  static const Duration _persistDelay = Duration(milliseconds: 500);
  static const int _positionPersistStepMs = 5000;
  static const String _volumePrefsKey = 'player_volume_percent';
  static const String _lastAudiblePrefsKey = 'player_volume_last_audible';

  final ConnectionManager connection;
  final StreamProxy proxy;
  final Future<void> proxyReady;
  final AudioCache? cache;
  final PlaybackHistory? history;
  final SharedPreferences? _prefs;
  final String? _snapshotKey;
  final PlaybackQueue _queue;
  final PlaybackVolume _volumeState;

  final AudioPlayer _player = AudioPlayer();
  late final PlaybackFader _fader;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<void>? _completeSub;
  StreamSubscription<PlayerState>? _stateSub;

  Track? current;
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  bool playing = false;
  bool loading = false;
  bool ended = false;
  String? error;

  bool _disposed = false;
  bool _sourceReady = false;
  bool _pausing = false;
  int _playSequence = 0;
  Timer? _persistTimer;
  int _lastPersistedPositionMs = 0;

  List<Track> get queue => _queue.tracks;
  int get queueIndex => _queue.currentIndex;
  PlaybackMode get mode => _queue.mode;

  double get progress {
    if (duration.inMilliseconds <= 0) return 0;
    final value = position.inMilliseconds / duration.inMilliseconds;
    return value.clamp(0.0, 1.0);
  }

  /// 应用内播放音量百分比（0-100%，1% 步进）。
  int get volumePercent => _volumeState.percent;

  /// 0.0-1.0 的播放器增益。
  double get volume => _volumeState.gain;

  bool get muted => _volumeState.muted;

  /// 蓝牙耳机连接时是否允许自动恢复播放。
  @override
  bool get canAutoResume =>
      current != null &&
      !playing &&
      !loading &&
      !_pausing &&
      error == null &&
      !ended;

  @override
  bool get isPlaying => playing;

  /// 当前模式接下来的曲目（歌词预加载用）。
  List<Track> upcomingTracks({int limit = 8}) => _queue.upcoming(limit: limit);

  Future<void> playFrom(List<Track> tracks, int index) async {
    if (tracks.isEmpty || index < 0 || index >= tracks.length) return;
    _queue.setQueue(tracks, index);
    ended = false;
    await _startCurrent();
  }

  Future<void> toggle() async {
    if (current == null || _pausing) return;
    if (playing) {
      await pauseWithFade();
      return;
    }
    if (error != null || !_playerHasSource) {
      // 恢复快照后尚未加载音频源：从保存的位置重新起播
      final startAt = _sourceReady ? Duration.zero : position;
      await _startCurrent(startAt: startAt);
      return;
    }
    await resumeWithFade();
  }

  bool get _playerHasSource =>
      _sourceReady && current != null && error == null;

  /// 渐入恢复播放（暂停中点击播放、蓝牙耳机连接自动播放均走这里）。
  @override
  Future<void> resumeWithFade() async {
    if (_disposed || current == null || playing || loading || _pausing) return;
    if (error != null) return;
    if (!_sourceReady) {
      await _startCurrent(startAt: position);
      return;
    }
    final seq = _playSequence;
    ended = false;
    try {
      _fader.reset(0);
      await _player.setVolume(0);
      if (_disposed || seq != _playSequence) return;
      await _player.resume();
      if (_disposed || seq != _playSequence) return;
      _schedulePersist();
      notifyListeners();
      unawaited(_fader.fadeIn(target: volume));
    } catch (e) {
      if (_disposed || seq != _playSequence) return;
      error = '恢复播放失败：$e';
      notifyListeners();
    }
  }

  /// 渐出后暂停（用户点暂停、蓝牙耳机断开自动暂停均走这里）。
  @override
  Future<void> pauseWithFade() async {
    if (_disposed || !playing || _pausing) return;
    _pausing = true;
    final seq = _playSequence;
    try {
      await _fader.fadeOut();
      if (_disposed || seq != _playSequence) return;
      // 渐出可能被静音切换等操作打断（fadeOut 返回 false），只要播放序列
      // 未变化（没有切歌/销毁）仍然必须真正暂停，避免暂停操作被静默吞掉。
      await _player.pause();
      if (_disposed || seq != _playSequence) return;
      playing = false;
      _schedulePersist();
      notifyListeners();
    } catch (e) {
      if (_disposed || seq != _playSequence) return;
      error = '暂停失败：$e';
      notifyListeners();
    } finally {
      if (seq == _playSequence) _pausing = false;
    }
  }

  Future<void> next() async {
    if (_queue.isEmpty) return;
    final nextIndex = _queue.nextManual();
    if (nextIndex == null) return;
    await _startCurrent();
  }

  Future<void> previous() async {
    if (_queue.isEmpty) return;
    if (position > const Duration(seconds: 3)) {
      await seek(Duration.zero);
      return;
    }
    final prevIndex = _queue.previousManual();
    if (prevIndex == null) return;
    await _startCurrent();
  }

  /// 播放失败后的重试：重新加载当前曲目，但不重置随机轮次。
  Future<void> retryCurrent() async {
    if (current == null && _queue.isEmpty) return;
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
      _persistSnapshotNow();
    } catch (e) {
      error = '跳转失败：$e';
      notifyListeners();
    }
  }

  /// 切换静音/取消静音（取消静音恢复为静音前的音量）。
  void toggleMute() {
    _volumeState.toggleMute();
    _applyVolumeChange();
  }

  /// 设置播放音量（0-100%，1% 步进），立即生效并持久化。
  void setVolumePercent(int percent) {
    if (!_volumeState.setPercent(percent)) return;
    _applyVolumeChange();
  }

  void _applyVolumeChange() {
    _fader.setImmediate(volume);
    unawaited(_prefs?.setInt(_volumePrefsKey, _volumeState.percent));
    unawaited(
      _prefs?.setInt(_lastAudiblePrefsKey, _volumeState.lastAudiblePercent),
    );
    notifyListeners();
  }

  /// 设置播放模式（连续播放 / 随机播放 / 单曲循环），并持久化。
  void setMode(PlaybackMode mode) {
    if (_queue.mode == mode) return;
    _queue.setMode(mode);
    unawaited(_prefs?.setString('playback_mode', mode.name));
    _schedulePersist();
    notifyListeners();
  }

  /// 依次切换：连续播放 → 随机播放 → 单曲循环 → 连续播放。
  void cycleMode() {
    setMode(_queue.mode.next);
  }

  Future<void> _handleTrackComplete() async {
    if (_disposed || _queue.isEmpty) return;
    if (_queue.mode == PlaybackMode.loopOne) {
      await _startCurrent();
      return;
    }
    final nextIndex = _queue.advanceOnComplete();
    if (nextIndex == null) {
      ended = true;
      playing = false;
      _schedulePersist();
      notifyListeners();
      return;
    }
    await _startCurrent();
  }

  Future<void> _startCurrent({Duration startAt = Duration.zero}) async {
    if (_disposed || _queue.isEmpty) return;
    final track = _queue.current;
    if (track == null) return;
    final seq = ++_playSequence;
    current = track;
    _sourceReady = false;
    ended = false;
    _pausing = false;
    cache?.setNowPlaying(track.id);
    error = null;
    loading = true;
    position = startAt < Duration.zero ? Duration.zero : startAt;
    duration = track.duration > 0
        ? Duration(milliseconds: (track.duration * 1000).round())
        : Duration.zero;
    _fader.reset(0);
    _schedulePersist();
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
      await _player.play(
        UrlSource(url),
        volume: 0,
        position: startAt > Duration.zero ? startAt : null,
      );
      if (_disposed || seq != _playSequence) return;
      _sourceReady = true;
      loading = false;
      notifyListeners();
      unawaited(_fader.fadeIn(target: volume));
      // 记录播放次数/时间，并在后台把这首歌缓存到本机（下次直接本地播放）
      cache?.recordPlayback(track, connection.ensureTunnel);
      history?.record(track);
    } catch (e) {
      if (_disposed || seq != _playSequence) return;
      loading = false;
      playing = false;
      _sourceReady = false;
      _fader.reset(0);
      error = '播放失败：${_describeError(e)}';
      notifyListeners();
    }
  }

  void _restoreSnapshot() {
    final prefs = _prefs;
    final key = _snapshotKey;
    if (prefs == null || key == null) return;
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final map = decoded.cast<String, dynamic>();
      final tracksRaw = map['tracks'];
      if (tracksRaw is! List) return;
      final tracks = <Track>[];
      for (final item in tracksRaw) {
        if (item is Map) {
          final track = Track.fromJson(item.cast<String, dynamic>());
          if (track.id.isNotEmpty) tracks.add(track);
        }
      }
      if (tracks.isEmpty) return;
      final modeRaw = prefs.getString('playback_mode') ?? map['mode']?.toString();
      final mode = parsePlaybackMode(modeRaw);
      final orderRaw = map['order'];
      List<int>? order;
      if (orderRaw is List) {
        order = orderRaw.whereType<num>().map((e) => e.toInt()).toList();
      }
      _queue.restore(
        tracks: tracks,
        currentIndex: (map['currentIndex'] as num?)?.toInt() ?? 0,
        mode: mode,
        order: order,
        cursor: (map['cursor'] as num?)?.toInt(),
      );
      current = _queue.current;
      final posMs = (map['position_ms'] as num?)?.toInt() ?? 0;
      position = Duration(milliseconds: posMs < 0 ? 0 : posMs);
      _lastPersistedPositionMs = position.inMilliseconds;
      duration = current != null && current!.duration > 0
          ? Duration(milliseconds: (current!.duration * 1000).round())
          : Duration.zero;
      _sourceReady = false;
      ended = false;
      _fader.reset(0);
    } catch (_) {
      // 忽略损坏的播放快照
    }
  }

  void _schedulePersist() {
    if (_prefs == null || _snapshotKey == null) return;
    _persistTimer?.cancel();
    _persistTimer = Timer(_persistDelay, _persistSnapshotNow);
  }

  /// 立即持久化当前播放队列与进度（应用切后台/退出前调用）。
  void persistSnapshot() => _persistSnapshotNow();

  void _persistSnapshotNow() {
    _persistTimer?.cancel();
    _persistTimer = null;
    _lastPersistedPositionMs = position.inMilliseconds;
    final prefs = _prefs;
    final key = _snapshotKey;
    if (prefs == null || key == null) return;
    try {
      if (_queue.isEmpty ||
          current == null ||
          _queue.length > _maxPersistedQueue) {
        unawaited(prefs.remove(key));
        return;
      }
      final data = <String, dynamic>{
        'tracks': _queue.tracks.map((t) => t.toJson()).toList(),
        'currentIndex': _queue.currentIndex,
        'mode': _queue.mode.name,
        'order': _queue.order,
        'cursor': _queue.cursor,
        'position_ms': position.inMilliseconds,
      };
      unawaited(prefs.setString(key, jsonEncode(data)));
    } catch (_) {
      // 持久化失败不影响播放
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
    _fader.cancel();
    _persistTimer?.cancel();
    _persistSnapshotNow();
    _posSub?.cancel();
    _durSub?.cancel();
    _completeSub?.cancel();
    _stateSub?.cancel();
    _player.dispose();
    super.dispose();
  }
}
