import 'dart:math';

import '../models/models.dart';

/// 播放模式：连续播放、随机播放、单曲循环。
enum PlaybackMode { sequential, shuffle, loopOne }

extension PlaybackModeLabel on PlaybackMode {
  String get label {
    switch (this) {
      case PlaybackMode.sequential:
        return '连续播放';
      case PlaybackMode.shuffle:
        return '随机播放';
      case PlaybackMode.loopOne:
        return '单曲循环';
    }
  }

  String get hint {
    switch (this) {
      case PlaybackMode.sequential:
        return '按列表顺序播放，播完最后一首停止';
      case PlaybackMode.shuffle:
        return '随机打乱顺序，一轮播完自动开始下一轮';
      case PlaybackMode.loopOne:
        return '单曲重复播放，手动切换仍可换歌';
    }
  }

  PlaybackMode get next {
    switch (this) {
      case PlaybackMode.sequential:
        return PlaybackMode.shuffle;
      case PlaybackMode.shuffle:
        return PlaybackMode.loopOne;
      case PlaybackMode.loopOne:
        return PlaybackMode.sequential;
    }
  }
}

PlaybackMode parsePlaybackMode(String? raw) {
  for (final mode in PlaybackMode.values) {
    if (mode.name == raw) return mode;
  }
  return PlaybackMode.sequential;
}

/// 播放队列与播放模式状态机。
///
/// - 连续播放：顺序递增，末尾自动停止；手动上一首/下一首在列表两端循环。
/// - 随机播放：每轮 Fisher-Yates 洗牌且一轮内不重复；播完自动开启新一轮，
///   新一轮第一首不会与上一轮最后一首相同；上一首按本轮随机顺序回退。
/// - 单曲循环：自动播完重播当前曲；手动上一首/下一首仍按列表切换。
class PlaybackQueue {
  PlaybackQueue({PlaybackMode mode = PlaybackMode.sequential, Random? random})
      : _mode = mode,
        _random = random ?? Random();

  final Random _random;

  List<Track> _tracks = <Track>[];
  List<int> _order = <int>[];
  int _currentIndex = -1;
  int _cursor = -1;
  PlaybackMode _mode;

  PlaybackMode get mode => _mode;
  List<Track> get tracks => List<Track>.unmodifiable(_tracks);
  int get currentIndex => _currentIndex;
  int get length => _tracks.length;
  bool get isEmpty => _tracks.isEmpty;
  List<int> get order => List<int>.unmodifiable(_order);
  int get cursor => _cursor;

  Track? get current {
    if (_currentIndex < 0 || _currentIndex >= _tracks.length) return null;
    return _tracks[_currentIndex];
  }

  void clear() {
    _tracks = <Track>[];
    _order = <int>[];
    _currentIndex = -1;
    _cursor = -1;
  }

  void setMode(PlaybackMode mode) {
    if (_mode == mode) return;
    final currentIndex = _currentIndex;
    _mode = mode;
    if (mode == PlaybackMode.shuffle) {
      _order = _buildShuffledOrder(pinnedFirst: currentIndex);
      _cursor = currentIndex >= 0 ? 0 : -1;
    } else {
      _order = List<int>.generate(_tracks.length, (i) => i);
      _cursor = currentIndex;
    }
  }

  void setQueue(List<Track> tracks, int index, {PlaybackMode? mode}) {
    if (mode != null) _mode = mode;
    if (tracks.isEmpty) {
      clear();
      return;
    }
    final safeIndex = index.clamp(0, tracks.length - 1);
    _tracks = List<Track>.from(tracks);
    _currentIndex = safeIndex;
    if (_mode == PlaybackMode.shuffle) {
      _order = _buildShuffledOrder(pinnedFirst: safeIndex);
      _cursor = 0;
    } else {
      _order = List<int>.generate(_tracks.length, (i) => i);
      _cursor = safeIndex;
    }
  }

  /// 用完整曲目列表替换当前队列，并让 [trackId] 保持为当前曲目。
  ///
  /// 随机模式下会以该曲目为首重新洗牌；曲目不在 [tracks] 中时返回 false
  /// 且不改动当前队列。
  bool replaceTracks(List<Track> tracks, String trackId) {
    if (tracks.isEmpty || trackId.isEmpty) return false;
    final index = tracks.indexWhere((t) => t.id == trackId);
    if (index < 0) return false;
    setQueue(tracks, index);
    return true;
  }

  /// 用新曲目列表替换当前队列。
  ///
  /// 若 [keepTrackId] 仍在 [tracks] 中，保留该曲目为当前曲目（随机模式下以
  /// 该曲目为首重新洗牌）并返回 true；否则按模式重新选择当前曲目（随机模式
  /// 随机选一首，其余模式取第一首）并返回 false。
  bool bindTracks(List<Track> tracks, {String? keepTrackId}) {
    if (tracks.isEmpty) {
      clear();
      return false;
    }
    if (keepTrackId != null &&
        keepTrackId.isNotEmpty &&
        replaceTracks(tracks, keepTrackId)) {
      return true;
    }
    final startIndex = _mode == PlaybackMode.shuffle
        ? _random.nextInt(tracks.length)
        : 0;
    setQueue(tracks, startIndex);
    return false;
  }

  /// 从当前快照恢复（用于重启后恢复上次队列）。
  void restore({
    required List<Track> tracks,
    required int currentIndex,
    required PlaybackMode mode,
    List<int>? order,
    int? cursor,
  }) {
    if (tracks.isEmpty) {
      clear();
      _mode = mode;
      return;
    }
    _mode = mode;
    _tracks = List<Track>.from(tracks);
    _currentIndex = currentIndex.clamp(0, _tracks.length - 1);
    final validOrder = order != null &&
        order.length == _tracks.length &&
        _isPermutation(order, _tracks.length);
    if (_mode == PlaybackMode.shuffle) {
      if (validOrder) {
        _order = List<int>.from(order);
        _cursor = (cursor ?? 0).clamp(0, _order.length - 1);
        // 保证 cursor 指向当前曲目
        final pos = _order.indexOf(_currentIndex);
        _cursor = pos >= 0 ? pos : 0;
        _currentIndex = _order[_cursor];
      } else {
        _order = _buildShuffledOrder(pinnedFirst: _currentIndex);
        _cursor = 0;
      }
    } else {
      _order = List<int>.generate(_tracks.length, (i) => i);
      _cursor = _currentIndex;
    }
  }

  /// 当前曲目自然播完后推进；返回新的曲目下标，连续播放到末尾返回 null。
  int? advanceOnComplete() {
    if (_tracks.isEmpty) return null;
    switch (_mode) {
      case PlaybackMode.loopOne:
        // 由调用方负责重播当前曲目
        return _currentIndex;
      case PlaybackMode.sequential:
        if (_cursor + 1 >= _order.length) return null;
        _cursor += 1;
        _currentIndex = _order[_cursor];
        return _currentIndex;
      case PlaybackMode.shuffle:
        if (_cursor + 1 < _order.length) {
          _cursor += 1;
          _currentIndex = _order[_cursor];
          return _currentIndex;
        }
        // 新一轮洗牌：首曲避开上一轮最后一首，避免连续重复
        _order = _buildShuffledOrder(avoidFirst: _currentIndex);
        _cursor = 0;
        _currentIndex = _order[0];
        return _currentIndex;
    }
  }

  /// 手动点下一首；随机模式按本轮顺序前进并在轮末开启新一轮。
  int? nextManual() {
    if (_tracks.isEmpty) return null;
    switch (_mode) {
      case PlaybackMode.shuffle:
        if (_cursor + 1 < _order.length) {
          _cursor += 1;
          _currentIndex = _order[_cursor];
          return _currentIndex;
        }
        _order = _buildShuffledOrder(avoidFirst: _currentIndex);
        _cursor = 0;
        _currentIndex = _order[0];
        return _currentIndex;
      case PlaybackMode.sequential:
      case PlaybackMode.loopOne:
        _currentIndex = (_currentIndex + 1) % _tracks.length;
        _cursor = _currentIndex;
        return _currentIndex;
    }
  }

  /// 手动点上一首；随机模式回退到本轮上一首，已在轮首时返回 null。
  int? previousManual() {
    if (_tracks.isEmpty) return null;
    switch (_mode) {
      case PlaybackMode.shuffle:
        if (_cursor <= 0) return null;
        _cursor -= 1;
        _currentIndex = _order[_cursor];
        return _currentIndex;
      case PlaybackMode.sequential:
      case PlaybackMode.loopOne:
        _currentIndex = (_currentIndex - 1 + _tracks.length) % _tracks.length;
        _cursor = _currentIndex;
        return _currentIndex;
    }
  }

  /// 按当前模式自动播完后将要播放的下一首曲目（用于下一首预缓存）。
  ///
  /// - 连续播放：当前曲目后一首；已是末尾返回 null；
  /// - 随机播放：本轮洗牌顺序中的下一首；轮末返回 null（新一轮首曲尚未确定）；
  /// - 单曲循环：自动播完仍是当前曲目，返回 null。
  Track? peekNext() {
    if (_tracks.isEmpty || _cursor < 0 || _cursor >= _order.length) return null;
    switch (_mode) {
      case PlaybackMode.loopOne:
        return null;
      case PlaybackMode.sequential:
      case PlaybackMode.shuffle:
        if (_cursor + 1 >= _order.length) return null;
        final index = _order[_cursor + 1];
        if (index < 0 || index >= _tracks.length) return null;
        return _tracks[index];
    }
  }

  /// 按当前模式预取接下来的曲目（用于歌词预加载）。
  List<Track> upcoming({int limit = 8}) {
    if (_tracks.isEmpty || limit <= 0) return <Track>[];
    final out = <Track>[];
    if (_mode == PlaybackMode.shuffle) {
      for (var i = _cursor + 1; i < _order.length && out.length < limit; i++) {
        out.add(_tracks[_order[i]]);
      }
      return out;
    }
    final start = _currentIndex;
    for (var i = start + 1; i < _tracks.length && out.length < limit; i++) {
      out.add(_tracks[i]);
    }
    return out;
  }

  List<int> _buildShuffledOrder({int? pinnedFirst, int? avoidFirst}) {
    final indices = List<int>.generate(_tracks.length, (i) => i);
    for (var i = indices.length - 1; i > 0; i--) {
      final j = _random.nextInt(i + 1);
      final tmp = indices[i];
      indices[i] = indices[j];
      indices[j] = tmp;
    }
    if (pinnedFirst != null &&
        pinnedFirst >= 0 &&
        pinnedFirst < _tracks.length) {
      indices.remove(pinnedFirst);
      indices.insert(0, pinnedFirst);
    } else if (avoidFirst != null &&
        indices.length > 1 &&
        indices[0] == avoidFirst) {
      final j = 1 + _random.nextInt(indices.length - 1);
      final tmp = indices[0];
      indices[0] = indices[j];
      indices[j] = tmp;
    }
    return indices;
  }

  static bool _isPermutation(List<int> values, int length) {
    if (values.length != length) return false;
    final seen = List<bool>.filled(length, false);
    for (final v in values) {
      if (v < 0 || v >= length || seen[v]) return false;
      seen[v] = true;
    }
    return true;
  }
}
