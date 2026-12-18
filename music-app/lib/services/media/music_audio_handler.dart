import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';

import '../../models/models.dart';
import '../player_controller.dart';
import '../play_queue.dart';
import 'media_session_base.dart';

/// 把 PlayerController 的状态映射为系统媒体会话（通知栏媒体卡片、锁屏、耳机按键），
/// 并将系统侧的控制指令（播放/暂停/上一首/下一首/拖动进度）转发回 PlayerController。
///
/// 状态推送做了去重：只在曲目/播放态/时长/模式等结构性变化或 seek 跳变时更新
/// PlaybackState，日常进度由系统按 updatePosition + speed 自行外推，避免逐帧刷通知。
class MusicAudioHandler extends BaseAudioHandler
    with SeekHandler
    implements MediaSessionHandle {
  MusicAudioHandler({this.artUri});

  static const MethodChannel _permissionChannel =
      MethodChannel('com.localmusic.music_app/notifications');
  static const int _seekJumpThresholdMs = 1500;
  static const int _queueWindowRadius = 24;

  final Uri? artUri;

  PlayerController? _player;
  String _lastSignature = '';
  String _lastItemKey = '';
  String _lastQueueKey = '';
  List<String> _windowTrackIds = const [];
  bool _lastPushedPlaying = false;
  int _lastPositionMs = 0;
  int _lastPushAtMs = 0;
  bool _permissionRequested = false;

  @override
  void attach(PlayerController player) {
    _player?.removeListener(_onPlayerChanged);
    _player = player;
    _lastSignature = '';
    _lastItemKey = '';
    _lastQueueKey = '';
    _windowTrackIds = const [];
    _lastPushedPlaying = false;
    player.addListener(_onPlayerChanged);
    _publish(force: true);
  }

  @override
  void detach() {
    _player?.removeListener(_onPlayerChanged);
    _player = null;
    _publishIdle();
  }

  void _onPlayerChanged() {
    _publish();
  }

  void _publish({bool force = false}) {
    final player = _player;
    if (player == null) return;
    final track = player.current;
    final playing = player.playing && !player.ended;
    final duration = player.duration > Duration.zero
        ? player.duration
        : (track != null && track.duration > 0
            ? Duration(milliseconds: (track.duration * 1000).round())
            : Duration.zero);
    final signature = _signatureOf(player, playing, duration);
    final now = DateTime.now().millisecondsSinceEpoch;
    final positionMs = player.position.inMilliseconds;
    if (!force && signature == _lastSignature) {
      final expected = _lastPushedPlaying && _lastPushAtMs > 0
          ? _lastPositionMs + (now - _lastPushAtMs)
          : _lastPositionMs;
      if ((positionMs - expected).abs() <= _seekJumpThresholdMs) return;
      // seek 或播放位置异常跳变：刷新基准位置，不重建媒体条目。
    }
    _lastSignature = signature;
    _lastPushedPlaying = playing;
    _lastPositionMs = positionMs;
    _lastPushAtMs = now;

    final window = track == null
        ? const _QueueWindow(<MediaItem>[], 0)
        : _buildQueueWindow(player, duration);
    final queueKey =
        '${window.index}|${window.items.map((item) => item.id).join(',')}';
    if (queueKey != _lastQueueKey) {
      _lastQueueKey = queueKey;
      _windowTrackIds =
          window.items.map((item) => item.id).toList(growable: false);
      queue.add(window.items);
    }

    final itemKey = track == null
        ? ''
        : '${track.id}|${track.displayTitle}|${track.displayArtist}|${track.album}|'
            '${duration.inMilliseconds}|$artUri';
    if (itemKey != _lastItemKey) {
      _lastItemKey = itemKey;
      mediaItem.add(track == null ? null : _mediaItemOf(track, duration));
    }

    final processingState = _processingStateOf(player, playing, track != null);
    playbackState.add(PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        if (playing) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: processingState,
      playing: playing,
      updatePosition: player.position,
      speed: playing ? 1.0 : 0.0,
      queueIndex: track == null ? null : window.index,
      repeatMode: player.mode == PlaybackMode.loopOne
          ? AudioServiceRepeatMode.one
          : AudioServiceRepeatMode.none,
      shuffleMode: player.mode == PlaybackMode.shuffle
          ? AudioServiceShuffleMode.all
          : AudioServiceShuffleMode.none,
      errorMessage: player.error,
    ));

    if (playing && !_permissionRequested) {
      _permissionRequested = true;
      unawaited(_ensureNotificationPermission());
    }
  }

  void _publishIdle() {
    _lastSignature = '';
    _lastItemKey = '';
    _lastQueueKey = '';
    _windowTrackIds = const [];
    _lastPushedPlaying = false;
    mediaItem.add(null);
    queue.add(const []);
    playbackState.add(PlaybackState());
  }

  String _signatureOf(
    PlayerController player,
    bool playing,
    Duration duration,
  ) {
    final track = player.current;
    return [
      track?.id ?? '',
      track?.displayTitle ?? '',
      track?.displayArtist ?? '',
      track?.album ?? '',
      playing,
      player.loading,
      player.ended,
      player.error ?? '',
      duration.inMilliseconds,
      player.mode.name,
      player.queueLength,
      player.queueIndex,
    ].join('|');
  }

  AudioProcessingState _processingStateOf(
    PlayerController player,
    bool playing,
    bool hasTrack,
  ) {
    if (player.error != null) return AudioProcessingState.error;
    if (player.loading) return AudioProcessingState.loading;
    if (!hasTrack) return AudioProcessingState.idle;
    if (player.ended) return AudioProcessingState.completed;
    return AudioProcessingState.ready;
  }

  MediaItem _mediaItemOf(Track track, Duration duration) => MediaItem(
        id: track.id,
        title: track.displayTitle,
        artist: track.displayArtist,
        album: track.album.isEmpty ? null : track.album,
        duration: duration > Duration.zero ? duration : null,
        artUri: artUri,
      );

  /// 按实际播放顺序（随机模式为洗牌顺序）构建系统队列窗口。
  _QueueWindow _buildQueueWindow(PlayerController player, Duration duration) {
    final tracks = player.queue;
    if (tracks.isEmpty) return const _QueueWindow(<MediaItem>[], 0);
    final order = player.playbackOrder;
    final ordered = <Track>[];
    if (order.length == tracks.length) {
      for (final index in order) {
        if (index >= 0 && index < tracks.length) ordered.add(tracks[index]);
      }
    }
    final useOrder = ordered.length == tracks.length;
    if (!useOrder) {
      ordered
        ..clear()
        ..addAll(tracks);
    }
    final cursor = useOrder ? player.playbackOrderIndex : player.queueIndex;
    final center = _clampIndex(cursor, ordered.length);
    final start =
        (center - _queueWindowRadius).clamp(0, ordered.length).toInt();
    final end =
        (center + _queueWindowRadius + 1).clamp(0, ordered.length).toInt();
    final items = <MediaItem>[];
    for (var i = start; i < end; i++) {
      final track = ordered[i];
      final itemDuration = i == center
          ? duration
          : (track.duration > 0
              ? Duration(milliseconds: (track.duration * 1000).round())
              : Duration.zero);
      items.add(MediaItem(
        id: track.id,
        title: track.displayTitle,
        artist: track.displayArtist,
        album: track.album.isEmpty ? null : track.album,
        duration: itemDuration > Duration.zero ? itemDuration : null,
        artUri: artUri,
      ));
    }
    return _QueueWindow(items, center - start);
  }

  int _clampIndex(int index, int length) {
    if (index < 0) return 0;
    if (index >= length) return length - 1;
    return index;
  }

  Future<void> _ensureNotificationPermission() async {
    try {
      await _permissionChannel.invokeMethod<bool>('ensurePermission');
    } catch (_) {
      // 通知权限不可用不影响播放，仅没有通知栏卡片
    }
  }

  @override
  Future<void> play() async {
    final player = _player;
    if (player == null) return;
    if (player.error != null) {
      await player.retryCurrent();
    } else {
      await player.resumeWithFade();
    }
    _publish(force: true);
  }

  @override
  Future<void> pause() async {
    final player = _player;
    if (player == null) return;
    await player.pauseWithFade();
    _publish(force: true);
  }

  @override
  Future<void> skipToNext() async {
    await _player?.next();
    _publish(force: true);
  }

  @override
  Future<void> skipToPrevious() async {
    await _player?.previous();
    _publish(force: true);
  }

  @override
  Future<void> seek(Duration position) async {
    await _player?.seek(position);
    _publish(force: true);
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    final player = _player;
    if (player == null) return;
    if (index < 0 || index >= _windowTrackIds.length) return;
    final trackId = _windowTrackIds[index];
    final tracks = player.queue;
    final realIndex = tracks.indexWhere((track) => track.id == trackId);
    if (realIndex < 0) return;
    await player.playFrom(tracks, realIndex, source: player.queueSource);
    _publish(force: true);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    final player = _player;
    if (player == null) return;
    switch (repeatMode) {
      case AudioServiceRepeatMode.one:
        player.setMode(PlaybackMode.loopOne);
        break;
      case AudioServiceRepeatMode.none:
      case AudioServiceRepeatMode.all:
      case AudioServiceRepeatMode.group:
        if (player.mode == PlaybackMode.loopOne) {
          player.setMode(PlaybackMode.sequential);
        }
        break;
    }
    _publish(force: true);
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    final player = _player;
    if (player == null) return;
    if (shuffleMode == AudioServiceShuffleMode.all) {
      if (player.mode != PlaybackMode.loopOne) {
        player.setMode(PlaybackMode.shuffle);
      }
    } else if (shuffleMode == AudioServiceShuffleMode.none) {
      if (player.mode == PlaybackMode.shuffle) {
        player.setMode(PlaybackMode.sequential);
      }
    }
    _publish(force: true);
  }

  @override
  Future<void> stop() async {
    final player = _player;
    if (player != null) {
      await player.pauseWithFade();
      if (player.current != null) {
        await player.seek(Duration.zero);
      }
    }
    _publishIdle();
  }

  @override
  Future<void> onNotificationDeleted() async {
    await stop();
  }
}

class _QueueWindow {
  const _QueueWindow(this.items, this.index);

  final List<MediaItem> items;
  final int index;
}
