import 'dart:async';
import 'dart:convert';

import 'package:audioplayers/audioplayers.dart' hide AudioCache;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cache/audio_cache.dart';
import '../models/models.dart';
import '../stream/stream_policy.dart';
import '../stream/stream_proxy.dart';
import 'audio_focus.dart';
import 'bluetooth_autoplay.dart';
import 'connection_manager.dart';
import 'daily_prefetch.dart';
import 'play_queue.dart';
import 'playback_fader.dart';
import 'playback_history.dart';
import 'playback_snapshot.dart';
import 'playback_volume.dart';
import 'shuffle_queue.dart';
import 'transcode_client.dart';

/// 播放队列与播放器状态管理。播放器访问的是流代理地址：
/// 原生端为 `http://127.0.0.1:{port}/stream/{id}`，Web 端为 `/stream/{id}`。
class PlayerController extends ChangeNotifier
    implements BluetoothPlaybackTarget, ShuffleQueueTarget {
  PlayerController({
    required this.connection,
    required this.proxy,
    required this.proxyReady,
    this.cache,
    this.history,
    this.policy,
    this.transcode,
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
    _nextPrefetch = NextTrackPrefetchCoordinator(
      cache: cache,
      isEnabled: () => _prefs?.getBool(kNextPrefetchEnabledPref) ?? true,
    );
    _restoreSnapshot();
    _focus = createAudioFocusCoordinator();
    // 音频焦点/耳机拔出由 audio_session 统一管理，播放器原生侧不再自行申请焦点。
    // 位置回调降频到 4Hz，避免默认逐帧跨平台调用造成无效耗电。
    _player.positionUpdater = TimerPositionUpdater(
      getPosition: _player.getCurrentPosition,
      interval: const Duration(milliseconds: 250),
    );
    unawaited(_focus.attach(
      onInterruption: _handleFocusInterruption,
      onBecomingNoisy: _handleBecomingNoisy,
    ));
    _posSub = _player.onPositionChanged.listen((p) {
      if (_disposed) return;
      position = p;
      _lastPositionChangeAtMs = DateTime.now().millisecondsSinceEpoch;
      if (_stallRecoverCount > 0 &&
          playing &&
          (p.inMilliseconds - _recoveryStartPositionMs).abs() >=
              _recoveryProgressResetMs) {
        _stallRecoverCount = 0;
      }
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
      cache?.setPlaybackActive(playing);
      if (playing) {
        error = null;
        final watch = _latencyWatch;
        if (watch != null) {
          _latencyWatch = null;
          debugPrint(
            '[play-latency] id=$_latencyTrackId step=playing '
            't=${watch.elapsedMilliseconds}ms',
          );
        }
      }
      if (wasPlaying != playing) {
        _schedulePersist();
      }
      notifyListeners();
    });
    // 监听原生播放器事件错误（如 MEDIA_ERROR_IO），结合停滞看门狗做断链自愈。
    _eventSub = _player.eventStream.listen(
      (event) {
        if (_disposed) return;
        if (event.eventType != AudioEventType.log) return;
        final message = event.logMessage ?? '';
        if (_isPlaybackErrorLog(message)) {
          _handleNativePlaybackError(message);
        }
      },
      onError: (Object e) {
        if (_disposed) return;
        _handleNativePlaybackError(e.toString());
      },
    );
    _stallTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _checkStall();
    });
  }

  static const int _maxPersistedQueue = maxPersistedQueueTracks;
  static const Duration _persistDelay = Duration(milliseconds: 500);
  static const int _positionPersistStepMs = 5000;
  static const Duration _tunnelTimeout = Duration(seconds: 15);
  static const Duration _playTimeout = Duration(seconds: 20);
  static const int _stallThresholdMs = 12000;
  static const int _maxStallRecoveries = 2;
  static const int _recoveryProgressResetMs = 2000;
  static const String _volumePrefsKey = 'player_volume_percent';
  static const String _lastAudiblePrefsKey = 'player_volume_last_audible';
  static final AudioContext _playerAudioContext = AudioContext(
    android: const AudioContextAndroid(
      audioFocus: AndroidAudioFocus.none,
      contentType: AndroidContentType.music,
      usageType: AndroidUsageType.media,
    ),
  );

  final ConnectionManager connection;
  final StreamProxy proxy;
  final Future<void> proxyReady;
  final StreamPolicy? policy;
  final TranscodeClient? transcode;
  final AudioCache? cache;
  final PlaybackHistory? history;
  final SharedPreferences? _prefs;
  final String? _snapshotKey;
  final PlaybackQueue _queue;
  final PlaybackVolume _volumeState;

  final AudioPlayer _player = AudioPlayer();
  late final PlaybackFader _fader;
  late final AudioFocusCoordinator _focus;
  late final NextTrackPrefetchCoordinator _nextPrefetch;
  Future<void>? _audioContextFuture;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<void>? _completeSub;
  StreamSubscription<PlayerState>? _stateSub;
  StreamSubscription<AudioEvent>? _eventSub;

  @override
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
  Timer? _stallTimer;
  int _lastPersistedPositionMs = 0;
  int _lastPositionChangeAtMs = 0;
  int _recoveryStartPositionMs = 0;
  int _stallRecoverCount = 0;
  bool _recoveringStall = false;
  bool _interruptedForResume = false;
  bool _focusDucked = false;
  String? _lastStartedTrackId;
  Stopwatch? _latencyWatch;
  String? _latencyTrackId;
  String? _queueSource;
  bool _queueSourceTracked = false;

  List<Track> get queue => _queue.tracks;
  int get queueIndex => _queue.currentIndex;
  @override
  int get queueLength => _queue.length;
  PlaybackMode get mode => _queue.mode;

  /// 当前播放队列对应的数据来源标识（例如首页筛选条件），用于判断能否把
  /// 队列扩展为同一来源的全量曲目。
  @override
  String? get queueSource => _queueSource;

  /// 当前队列来源是否已被记录（旧版本快照没有来源信息）。
  @override
  bool get queueSourceTracked => _queueSourceTracked;

  /// 当前模式下的实际播放顺序（曲目下标队列；随机模式为洗牌顺序）。
  List<int> get playbackOrder => _queue.order;

  /// 当前曲目在 [playbackOrder] 中的位置；空队列返回 -1。
  int get playbackOrderIndex {
    if (_queue.isEmpty) return -1;
    if (_queue.mode == PlaybackMode.shuffle) return _queue.cursor;
    return _queue.currentIndex;
  }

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

  Future<void> playFrom(
    List<Track> tracks,
    int index, {
    String? source,
  }) async {
    if (tracks.isEmpty || index < 0 || index >= tracks.length) return;
    _queueSource = source;
    _queueSourceTracked = true;
    _queue.setQueue(tracks, index);
    ended = false;
    await _startCurrent();
  }

  /// 用同一来源的完整曲目列表替换播放队列（保持当前曲目与播放进度）。
  ///
  /// 不重新加载音频源，因此不会打断播放；随机模式下会以当前曲目为首重新
  /// 洗牌，使后续随机播放覆盖完整曲目列表。来源不一致（用户在拉取期间切到
  /// 了其它播放列表）或当前曲目不在新列表中时返回 false。
  @override
  bool expandQueue(
    List<Track> tracks, {
    String? keepTrackId,
    String? source,
    bool adopt = false,
  }) {
    if (_disposed || tracks.isEmpty) return false;
    final canAdopt = adopt && _queueSource == null && !_queueSourceTracked;
    if (source != _queueSource && !canAdopt) return false;
    final currentId = current?.id ?? keepTrackId ?? '';
    if (currentId.isEmpty) return false;
    if (!_queue.replaceTracks(tracks, currentId)) return false;
    _queueSource = source;
    _queueSourceTracked = true;
    _schedulePersist();
    if (playing) _scheduleNextPrefetch();
    notifyListeners();
    return true;
  }

  /// 把播放队列切换为 [tracks]，来源记为 [source]。
  ///
  /// 当前曲目仍在 [tracks] 中时保留当前曲目与播放进度（随机模式下以当前
  /// 曲目为首重洗），不打断播放；否则从列表中选一首作为当前曲目（随机模式
  /// 随机选），原在播放/加载则继续起播，原为暂停则只切换队列不自动起播。
  bool bindQueue(List<Track> tracks, {String? source}) {
    if (_disposed || tracks.isEmpty) return false;
    final currentId = current?.id ?? '';
    final kept = _queue.bindTracks(tracks, keepTrackId: currentId);
    _queueSource = source;
    _queueSourceTracked = true;
    if (kept) {
      current = _queue.current;
      _schedulePersist();
      if (playing) {
        _scheduleNextPrefetch();
      } else {
        _nextPrefetch.cancel();
      }
      notifyListeners();
      return true;
    }
    if (playing || loading) {
      ended = false;
      unawaited(_startCurrent());
      return true;
    }
    _playSequence++;
    if (_sourceReady) {
      unawaited(_player.stop().catchError((Object _) {}));
    }
    current = _queue.current;
    position = Duration.zero;
    duration = current != null && current!.duration > 0
        ? Duration(milliseconds: (current!.duration * 1000).round())
        : Duration.zero;
    _sourceReady = false;
    playing = false;
    loading = false;
    error = null;
    ended = false;
    _pausing = false;
    _interruptedForResume = false;
    _focusDucked = false;
    _lastStartedTrackId = null;
    _lastPositionChangeAtMs = DateTime.now().millisecondsSinceEpoch;
    _fader.reset(0);
    cache?.setNowPlaying(current?.id);
    cache?.setPlaybackActive(false);
    _nextPrefetch.cancel();
    _schedulePersist();
    notifyListeners();
    return true;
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

  bool get _playerHasSource => _sourceReady && current != null && error == null;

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
    _interruptedForResume = false;
    try {
      await _ensureAudioContext();
      if (_disposed || seq != _playSequence) return;
      await _focus.setActive(true);
      if (_disposed || seq != _playSequence) return;
      _fader.reset(0);
      await _player.setVolume(0);
      if (_disposed || seq != _playSequence) return;
      await _player.resume();
      if (_disposed || seq != _playSequence) return;
      _schedulePersist();
      notifyListeners();
      unawaited(_fader.fadeIn(target: volume));
      _scheduleNextPrefetch();
    } catch (e) {
      if (_disposed || seq != _playSequence) return;
      error = '恢复播放失败：$e';
      notifyListeners();
    }
  }

  /// 渐出后暂停（用户点暂停、蓝牙耳机断开自动暂停均走这里）。
  @override
  Future<void> pauseWithFade({bool releaseAudioFocus = true}) async {
    if (_disposed || !playing || _pausing) return;
    _pausing = true;
    final seq = _playSequence;
    if (releaseAudioFocus) {
      _interruptedForResume = false;
      _focusDucked = false;
    }
    try {
      await _fader.fadeOut();
      if (_disposed || seq != _playSequence) return;
      // 渐出可能被静音切换等操作打断（fadeOut 返回 false），只要播放序列
      // 未变化（没有切歌/销毁）仍然必须真正暂停，避免暂停操作被静默吞掉。
      await _player.pause();
      if (_disposed || seq != _playSequence) return;
      playing = false;
      cache?.setPlaybackActive(false);
      _nextPrefetch.cancel();
      if (releaseAudioFocus) unawaited(_focus.setActive(false));
      _schedulePersist();
      notifyListeners();
    } catch (e) {
      if (_disposed || seq != _playSequence) return;
      if (releaseAudioFocus) unawaited(_focus.setActive(false));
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
    if (!_sourceReady) {
      // 恢复快照后音源尚未加载：只记录位置，下次起播会从该位置开始，
      // 直接对尚未准备的播放器 seek 会失败并覆盖错误提示。
      _persistSnapshotNow();
      return;
    }
    final seq = _playSequence;
    try {
      await _player.seek(clamped);
      if (_disposed || seq != _playSequence) return;
      _persistSnapshotNow();
    } catch (e) {
      if (_disposed || seq != _playSequence) return;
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
    if (playing) _scheduleNextPrefetch();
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
      cache?.setPlaybackActive(false);
      _nextPrefetch.cancel();
      _interruptedForResume = false;
      _focusDucked = false;
      unawaited(_focus.setActive(false));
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
    _nextPrefetch.cancel(clear: false);
    final seq = ++_playSequence;
    final hadSource = _sourceReady;
    final latency = Stopwatch()..start();
    void mark(String step, [String detail = '']) {
      debugPrint(
        '[play-latency] id=${track.id} step=$step '
        't=${latency.elapsedMilliseconds}ms${detail.isEmpty ? '' : ' $detail'}',
      );
    }
    mark('begin');
    if (startAt == Duration.zero || track.id != _lastStartedTrackId) {
      _stallRecoverCount = 0;
    }
    _lastStartedTrackId = track.id;
    current = track;
    _sourceReady = false;
    ended = false;
    _pausing = false;
    _interruptedForResume = false;
    _focusDucked = false;
    cache?.setNowPlaying(track.id);
    error = null;
    loading = true;
    position = startAt < Duration.zero ? Duration.zero : startAt;
    _lastPositionChangeAtMs = DateTime.now().millisecondsSinceEpoch;
    duration = track.duration > 0
        ? Duration(milliseconds: (track.duration * 1000).round())
        : Duration.zero;
    _fader.reset(0);
    _schedulePersist();
    notifyListeners();

    try {
      await proxyReady.timeout(_tunnelTimeout);
      if (_disposed || seq != _playSequence) return;
      mark('proxy_ready');

      final policy = this.policy;
      final cache = this.cache;
      // 建链与本地缓存索引加载并行：已缓存的曲目直接由本地代理提供，
      // 不必等待隧道；未缓存的曲目也尽早开始建链。
      final tunnelFuture = connection.ensureTunnel();
      if (cache != null) {
        try {
          await cache.ensureInitialized().timeout(const Duration(seconds: 2));
        } catch (_) {}
        if (_disposed || seq != _playSequence) return;
      }
      // 曲目边界升档：原文件已有完整缓存且未强制省流时，直接请求本地 orig；
      // 不在当前曲播放中切源，保证切换无间隙。
      final origCached =
          cache?.hasVariant(track.id, cacheVariantOrig) ?? false;
      final useOrig = origCached && !(policy?.forceLow ?? false);
      final favorite = cache?.isFavoriteTrack(track.id) ?? false;
      final lowCached =
          cache?.hasVariant(track.id, cacheVariantLow128) ?? false;
      // 本地已有任一完整变体即可直接命中缓存，无需等待隧道建链。
      final servedLocally = origCached || lowCached;
      if (servedLocally) {
        mark('local_cache', 'orig=$origCached low=$lowCached');
      } else {
        final tunnel = await tunnelFuture.timeout(_tunnelTimeout);
        if (_disposed || seq != _playSequence) return;
        if (tunnel == null) {
          throw Exception(connection.error ?? '本地代理未连接');
        }
        mark('tunnel_ready');
      }

      if (policy != null &&
          !useOrig &&
          policy.shouldRequestLow(track, favorite: favorite)) {
        final transcoder = transcode;
        if (!policy.transcodeSupported &&
            transcoder != null &&
            !transcoder.unsupported) {
          // 首次中继/强制省流播放：先探测 Agent 是否支持转码。
          try {
            final status = await transcoder
                .refreshStatus()
                .timeout(const Duration(seconds: 3));
            if (status != null) policy.transcodeSupported = status.available;
          } catch (_) {}
          if (_disposed || seq != _playSequence) return;
          mark('transcode_probe', 'supported=${policy.transcodeSupported}');
        }
        // 不再等待整首转码：Agent 在 /stream 上边转码边传输（low 变体），
        // 已缓存变体则直接命中本地文件。
      }

      await _ensureAudioContext();
      if (_disposed || seq != _playSequence) return;
      await _focus.setActive(true);
      if (_disposed || seq != _playSequence) return;
      mark('audio_ready');

      final url = proxy.streamUrl(
        track.id,
        quality: policy
            ?.qualityFor(track, origCached: useOrig, favorite: favorite)
            .wireName,
      );
      if (hadSource) {
        await _player.stop();
        if (_disposed || seq != _playSequence) return;
      }
      mark('play_start');
      _latencyTrackId = track.id;
      _latencyWatch = latency;
      await _player
          .play(
            UrlSource(url),
            volume: 0,
            position: startAt > Duration.zero ? startAt : null,
          )
          .timeout(_playTimeout);
      if (_disposed || seq != _playSequence) return;
      _sourceReady = true;
      loading = false;
      _lastPositionChangeAtMs = DateTime.now().millisecondsSinceEpoch;
      _recoveryStartPositionMs = position.inMilliseconds;
      cache?.setPlaybackActive(true);
      notifyListeners();
      mark('play_done');
      unawaited(_fader.fadeIn(target: volume));
      // 记录播放次数/时间，并在后台把这首歌缓存到本机（下次直接本地播放）
      cache?.recordPlayback(track, connection.ensureTunnel, policy: policy);
      history?.record(track);
      _scheduleNextPrefetch();
    } catch (e) {
      if (_disposed || seq != _playSequence) return;
      _nextPrefetch.cancel();
      _latencyWatch = null;
      // 超时后底层可能仍在准备并迟到起播，主动停止一次避免“幽灵播放”。
      unawaited(_player.stop().catchError((Object _) {}));
      unawaited(_focus.setActive(false));
      loading = false;
      playing = false;
      cache?.setPlaybackActive(false);
      _sourceReady = false;
      _fader.reset(0);
      error = '播放失败：${_describeError(e)}';
      mark('failed', _describeError(e));
      notifyListeners();
    }
  }

  /// 为当前队列的下一首调度预取（仅多缓存一首；无下一首时会清理预取）。
  void _scheduleNextPrefetch() {
    _nextPrefetch.schedule(
      upcomingProvider: () {
        final next = _queue.peekNext();
        return next == null ? const <Track>[] : <Track>[next];
      },
      isPlaying: () => !_disposed && playing && _sourceReady && error == null,
      tunnelProvider: connection.ensureTunnel,
      policy: policy,
    );
  }

  /// 偏好开关变化后重新评估预取（例如刚在设置里打开下一首预缓存）。
  void refreshNextPrefetch() {
    if (_disposed || current == null) return;
    if (playing && _sourceReady && error == null) {
      _scheduleNextPrefetch();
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
      final modeRaw =
          prefs.getString('playback_mode') ?? map['mode']?.toString();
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
      final sourceRaw = map['queue_source'];
      _queueSource =
          sourceRaw is String && sourceRaw.isNotEmpty ? sourceRaw : null;
      _queueSourceTracked = map['source_tracked'] == true;
      current = _queue.current;
      final posMs = (map['position_ms'] as num?)?.toInt() ?? 0;
      position = Duration(milliseconds: posMs < 0 ? 0 : posMs);
      _lastPersistedPositionMs = position.inMilliseconds;
      duration = current != null && current!.duration > 0
          ? Duration(milliseconds: (current!.duration * 1000).round())
          : Duration.zero;
      _sourceReady = false;
      ended = false;
      _lastPositionChangeAtMs = DateTime.now().millisecondsSinceEpoch;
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
      if (_queue.isEmpty || current == null) {
        unawaited(prefs.remove(key));
        return;
      }
      // 队列过大时只持久化当前曲目附近的窗口，避免整库快照被直接丢弃。
      final data = buildPlaybackSnapshot(
        tracks: _queue.tracks,
        currentIndex: _queue.currentIndex,
        mode: _queue.mode,
        order: _queue.order,
        cursor: _queue.cursor,
        position: position,
        maxTracks: _maxPersistedQueue,
        queueSource: _queueSource,
      );
      unawaited(prefs.setString(key, jsonEncode(data)));
    } catch (_) {
      // 持久化失败不影响播放
    }
  }

  Future<void> _ensureAudioContext() {
    return _audioContextFuture ??=
        _player.setAudioContext(_playerAudioContext).catchError((Object _) {});
  }

  bool _isPlaybackErrorLog(String message) =>
      message.contains('AndroidAudioError') || message.contains('MEDIA_ERROR');

  void _handleNativePlaybackError(String message) {
    if (_disposed || !playing || !_sourceReady || loading || _pausing) return;
    if (error != null) return;
    debugPrint('player error event: $message');
    _recoverFromStall();
  }

  void _checkStall() {
    if (_disposed ||
        !playing ||
        !_sourceReady ||
        loading ||
        _pausing ||
        error != null ||
        _recoveringStall) {
      return;
    }
    if (duration <= Duration.zero ||
        position + const Duration(seconds: 2) >= duration) {
      return;
    }
    final last = _lastPositionChangeAtMs;
    if (last <= 0) return;
    final idleMs = DateTime.now().millisecondsSinceEpoch - last;
    if (idleMs < _stallThresholdMs) return;
    _recoverFromStall();
  }

  void _recoverFromStall() {
    if (_disposed || _recoveringStall) return;
    if (current == null) return;
    if (_stallRecoverCount >= _maxStallRecoveries) {
      _sourceReady = false;
      playing = false;
      cache?.setPlaybackActive(false);
      error = '播放中断，请点击重试';
      notifyListeners();
      return;
    }
    _stallRecoverCount++;
    _recoveringStall = true;
    _recoveryStartPositionMs = position.inMilliseconds;
    _lastPositionChangeAtMs = DateTime.now().millisecondsSinceEpoch;
    unawaited(_startCurrent(startAt: position).whenComplete(() {
      _recoveringStall = false;
    }));
  }

  void _handleFocusInterruption(bool begin, AudioFocusInterruptionType type) {
    if (_disposed) return;
    if (begin) {
      switch (type) {
        case AudioFocusInterruptionType.duck:
          if (!playing) return;
          _focusDucked = true;
          _applyFocusDuck();
          return;
        case AudioFocusInterruptionType.pause:
          if (!playing || _pausing) return;
          _interruptedForResume = true;
          unawaited(pauseWithFade(releaseAudioFocus: false));
          return;
        case AudioFocusInterruptionType.unknown:
          _interruptedForResume = false;
          if (playing && !_pausing) {
            unawaited(pauseWithFade());
          }
          return;
      }
    }
    if (_focusDucked) {
      _focusDucked = false;
      _restoreFocusDuck();
    }
    if (_interruptedForResume &&
        current != null &&
        !playing &&
        !loading &&
        error == null) {
      _interruptedForResume = false;
      unawaited(_resumeAfterInterruption());
    }
  }

  Future<void> _resumeAfterInterruption() async {
    // 若暂停渐出尚未结束，稍等后再恢复播放。
    for (var i = 0; i < 10 && _pausing && !_disposed; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (_disposed || playing || loading || error != null) return;
    await resumeWithFade();
  }

  void _handleBecomingNoisy() {
    if (_disposed) return;
    _interruptedForResume = false;
    if (playing && !_pausing) {
      unawaited(pauseWithFade());
    }
  }

  void _applyFocusDuck() {
    if (!_focusDucked) return;
    _fader.setImmediate(volume * 0.3);
  }

  void _restoreFocusDuck() {
    _fader.setImmediate(volume);
  }

  String _describeError(Object e) {
    final text = e.toString().replaceFirst('Exception: ', '');
    if (text.contains('Service Worker')) return text;
    if (e is TimeoutException) return '等待网络或加载音频超时';
    return text;
  }

  @override
  void dispose() {
    _disposed = true;
    cache?.setPlaybackActive(false);
    _playSequence++;
    _fader.cancel();
    _persistTimer?.cancel();
    _stallTimer?.cancel();
    _stallTimer = null;
    _persistSnapshotNow();
    _posSub?.cancel();
    _durSub?.cancel();
    _completeSub?.cancel();
    _stateSub?.cancel();
    _eventSub?.cancel();
    _nextPrefetch.dispose();
    unawaited(_focus.dispose());
    _player.dispose();
    super.dispose();
  }
}
