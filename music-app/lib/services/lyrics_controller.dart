import 'dart:async';

import 'package:flutter/foundation.dart';

import '../lyrics/lrc.dart';
import '../lyrics/lyrics_repository.dart';
import '../models/models.dart';
import 'player_controller.dart';

/// 跟随当前播放曲目加载歌词，并向 App 歌词页与桌面小部件提供“当前句”。
class LyricsController extends ChangeNotifier {
  LyricsController({required this.player, required this.repository}) {
    player.addListener(_onPlayerChanged);
    _onPlayerChanged();
  }

  final PlayerController player;
  final LyricsRepository repository;

  String? _trackId;
  Track? _track;
  LyricsStatus status = LyricsStatus.idle;
  LyricsDocument? document;
  String? error;
  int _requestSeq = 0;
  bool _disposed = false;

  Track? get track => _track;

  void _onPlayerChanged() {
    if (_disposed) return;
    final current = player.current;
    if (current == null) {
      if (_trackId != null) {
        _trackId = null;
        _track = null;
        status = LyricsStatus.idle;
        document = null;
        error = null;
        _requestSeq++;
        notifyListeners();
      }
      return;
    }
    if (current.id == _trackId) return;
    _trackId = current.id;
    _track = current;
    unawaited(_load(current));
  }

  Future<void> _load(Track track, {bool forceRefresh = false}) async {
    final seq = ++_requestSeq;
    status = LyricsStatus.loading;
    document = null;
    error = null;
    notifyListeners();
    try {
      final result = await repository.load(track, forceRefresh: forceRefresh);
      if (_disposed || seq != _requestSeq) return;
      status = result.status;
      document = result.document;
      notifyListeners();
    } catch (e) {
      if (_disposed || seq != _requestSeq) return;
      status = LyricsStatus.error;
      error = e.toString();
      notifyListeners();
    }
  }

  /// 用户主动重试：跳过本地“未找到”/旧缓存，重新向 LRCLIB 查询。
  Future<void> retry() async {
    final current = _track ?? player.current;
    if (current == null) return;
    _track = current;
    _trackId = current.id;
    await _load(current, forceRefresh: true);
  }

  /// 当前播放位置对应的歌词行下标；无同步歌词或尚未到第一句时返回 -1。
  int indexAt(Duration position) {
    final doc = document;
    if (status != LyricsStatus.found || doc == null || !doc.synced) return -1;
    return doc.indexAt(position);
  }

  /// 供小部件与歌词页展示的当前歌词句；没有同步歌词或尚未开始时返回 null。
  String? lineTextAt(Duration position) {
    final doc = document;
    if (status != LyricsStatus.found || doc == null || !doc.synced) return null;
    final index = doc.indexAt(position);
    if (index < 0) return null;
    final text = doc.lines[index].text.trim();
    return text.isEmpty ? null : text;
  }

  @override
  void dispose() {
    _disposed = true;
    _requestSeq++;
    player.removeListener(_onPlayerChanged);
    super.dispose();
  }
}
