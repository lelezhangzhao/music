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

  static const int _prefetchCount = 8;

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
    _prefetchUpcoming(current);
  }

  void _prefetchUpcoming(Track current) {
    final queue = player.queue;
    final index = player.queueIndex;
    if (queue.isEmpty || index < 0 || index >= queue.length) return;
    final upcoming = <Track>[];
    for (var i = index + 1;
        i < queue.length && upcoming.length < _prefetchCount;
        i++) {
      final item = queue[i];
      if (item.id.isNotEmpty && item.id != current.id) {
        upcoming.add(item);
      }
    }
    if (upcoming.isNotEmpty) {
      unawaited(repository.prefetch(upcoming));
    }
  }

  Future<void> _load(Track track, {bool forceRefresh = false}) async {
    await _runLoad(() => repository.load(track, forceRefresh: forceRefresh));
  }

  Future<void> _runLoad(Future<LyricsFetchResult> Function() task) async {
    final seq = ++_requestSeq;
    status = LyricsStatus.loading;
    document = null;
    error = null;
    notifyListeners();
    try {
      final result = await task();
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

  /// 用户主动重试：让本地代理忽略 ETag 重新查询歌词。
  Future<void> retry() async {
    final current = _track ?? player.current;
    if (current == null) return;
    _track = current;
    _trackId = current.id;
    await _load(current, forceRefresh: true);
  }

  /// 清除当前歌曲的已存歌词（含手工导入）并让本地代理重新匹配。
  Future<void> rematch() async {
    final current = _track ?? player.current;
    if (current == null) return;
    _track = current;
    _trackId = current.id;
    await _runLoad(() => repository.rematch(current));
  }

  /// 手工导入当前歌曲歌词（LRC 或纯文本）；解析与持久化由本地代理完成。
  /// 失败时抛出异常，由界面提示用户。
  Future<void> importManual(String text) async {
    final current = _track ?? player.current;
    if (current == null) return;
    final result = await repository.importManual(current, text);
    if (_disposed) return;
    _requestSeq++;
    _track = current;
    _trackId = current.id;
    status = result.status;
    document = result.document;
    error = null;
    notifyListeners();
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

  /// 从当前位置起最多 [maxLines] 句的歌词排程，供小部件原生侧在换句边界切换文本。
  List<Map<String, Object>> lyricScheduleAt(
    Duration position, {
    int maxLines = 8,
  }) {
    final doc = document;
    if (status != LyricsStatus.found || doc == null || !doc.synced) {
      return const <Map<String, Object>>[];
    }
    final current = doc.indexAt(position);
    final begin = current < 0 ? 0 : current;
    final out = <Map<String, Object>>[];
    for (var i = begin; i < doc.lines.length && out.length < maxLines; i++) {
      final text = doc.lines[i].text.trim();
      if (text.isEmpty) continue;
      out.add(<String, Object>{
        't': doc.lines[i].time.inMilliseconds,
        's': text,
      });
    }
    return out;
  }

  @override
  void dispose() {
    _disposed = true;
    _requestSeq++;
    player.removeListener(_onPlayerChanged);
    super.dispose();
  }
}
