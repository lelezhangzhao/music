import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';

/// 单条播放记录：曲目快照 + 最近一次播放时间。
class PlaybackHistoryEntry {
  const PlaybackHistoryEntry({
    required this.track,
    required this.playedAt,
  });

  final Track track;
  final DateTime playedAt;

  Map<String, dynamic> toJson() => {
        'track': track.toJson(),
        'played_at': playedAt.millisecondsSinceEpoch,
      };

  static PlaybackHistoryEntry? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, dynamic>();
    final trackRaw = map['track'];
    if (trackRaw is! Map) return null;
    final track = Track.fromJson(trackRaw.cast<String, dynamic>());
    if (track.id.isEmpty) return null;
    final ms = (map['played_at'] as num?)?.toInt() ?? 0;
    if (ms <= 0) return null;
    return PlaybackHistoryEntry(
      track: track,
      playedAt: DateTime.fromMillisecondsSinceEpoch(ms),
    );
  }
}

/// 本地播放记录：最多保留 100 条，按播放时间倒序（最新在最上面），
/// 同一首曲目只保留最新一条，不重复。
class PlaybackHistory extends ChangeNotifier {
  PlaybackHistory({
    SharedPreferences? prefs,
    DateTime Function()? now,
  })  : _prefs = prefs,
        _now = now ?? DateTime.now {
    _entries.addAll(_loadFromPrefs());
  }

  static const int maxEntries = 100;
  static const String prefsKey = 'playback_history_v1';

  final SharedPreferences? _prefs;
  final DateTime Function() _now;
  final List<PlaybackHistoryEntry> _entries = <PlaybackHistoryEntry>[];

  /// 播放记录（最新在前）。
  List<PlaybackHistoryEntry> get entries => List.unmodifiable(_entries);

  int get length => _entries.length;

  bool get isEmpty => _entries.isEmpty;

  List<Track> get tracks =>
      _entries.map((e) => e.track).toList(growable: false);

  /// 记录一次播放：同一曲目去重后移动到最前并更新时间，超出上限截断。
  void record(Track track) {
    if (track.id.isEmpty) return;
    final entry = PlaybackHistoryEntry(track: track, playedAt: _now());
    _entries.removeWhere((e) => e.track.id == track.id);
    // 列表已按时间倒序：插入到第一个不比它新的记录之前，保持有序且最新在前。
    var index = 0;
    while (index < _entries.length &&
        _entries[index].playedAt.isAfter(entry.playedAt)) {
      index++;
    }
    _entries.insert(index, entry);
    if (_entries.length > maxEntries) {
      _entries.removeRange(maxEntries, _entries.length);
    }
    _persist();
    notifyListeners();
  }

  /// 清空全部播放记录。
  void clear() {
    if (_entries.isEmpty) return;
    _entries.clear();
    unawaited(_prefs?.remove(prefsKey));
    notifyListeners();
  }

  List<PlaybackHistoryEntry> _loadFromPrefs() {
    final raw = _prefs?.getString(prefsKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final byId = <String, PlaybackHistoryEntry>{};
      for (final item in decoded) {
        final entry = PlaybackHistoryEntry.fromJson(item);
        if (entry == null) continue;
        // 去重：同一曲目保留播放时间最新的一条
        final old = byId[entry.track.id];
        if (old == null || entry.playedAt.isAfter(old.playedAt)) {
          byId[entry.track.id] = entry;
        }
      }
      final list = byId.values.toList()
        ..sort((a, b) => b.playedAt.compareTo(a.playedAt));
      if (list.length > maxEntries) {
        list.removeRange(maxEntries, list.length);
      }
      return list;
    } catch (_) {
      // 忽略损坏的播放记录
      return const [];
    }
  }

  void _persist() {
    final prefs = _prefs;
    if (prefs == null) return;
    try {
      final raw = jsonEncode(
        _entries.map((e) => e.toJson()).toList(growable: false),
      );
      unawaited(prefs.setString(prefsKey, raw));
    } catch (_) {
      // 持久化失败不影响播放
    }
  }
}
