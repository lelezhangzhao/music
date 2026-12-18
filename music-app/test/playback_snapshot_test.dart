import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/play_queue.dart';
import 'package:music_app/services/playback_snapshot.dart';

List<Track> _tracks(int count) => List<Track>.generate(
      count,
      (i) => Track(
        id: 't$i',
        title: 'Title $i',
        artist: 'Artist $i',
        ext: 'mp3',
        duration: 200,
      ),
    );

void main() {
  test('播放快照：超过窗口上限时截取当前曲目附近的窗口并保持顺序恢复', () {
    final tracks = _tracks(1000);
    final queue = PlaybackQueue();
    queue.setQueue(tracks, 800);
    final snapshot = buildPlaybackSnapshot(
      tracks: queue.tracks,
      currentIndex: queue.currentIndex,
      mode: queue.mode,
      order: queue.order,
      cursor: queue.cursor,
      position: const Duration(seconds: 42),
    );
    final savedTracks = snapshot['tracks'] as List;
    expect(savedTracks.length, maxPersistedQueueTracks);
    // 队列末尾不足 300 首，窗口回退到 [400, 1000)，当前曲目位于窗口内下标 400。
    expect(snapshot['currentIndex'], 400);
    expect(snapshot['position_ms'], 42000);

    final restored = PlaybackQueue();
    restored.restore(
      tracks: savedTracks
          .map((e) => Track.fromJson((e as Map).cast<String, dynamic>()))
          .toList(),
      currentIndex: snapshot['currentIndex'] as int,
      mode: PlaybackMode.sequential,
      order: (snapshot['order'] as List).cast<int>(),
      cursor: snapshot['cursor'] as int,
    );
    expect(restored.current?.id, 't800');
    expect(restored.length, maxPersistedQueueTracks);
  });

  test('播放快照：随机模式窗口仍保留合法洗牌顺序与当前曲目', () {
    final tracks = _tracks(1000);
    final queue = PlaybackQueue(mode: PlaybackMode.shuffle, random: Random(7));
    queue.setQueue(tracks, 600);
    final snapshot = buildPlaybackSnapshot(
      tracks: queue.tracks,
      currentIndex: queue.currentIndex,
      mode: queue.mode,
      order: queue.order,
      cursor: queue.cursor,
      position: const Duration(seconds: 12),
    );
    final savedTracks = (snapshot['tracks'] as List)
        .map((e) => Track.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
    final order = (snapshot['order'] as List).cast<int>();
    expect(savedTracks.length, maxPersistedQueueTracks);
    expect(isValidPlaybackOrder(order, savedTracks.length), isTrue);

    final restored = PlaybackQueue();
    restored.restore(
      tracks: savedTracks,
      currentIndex: snapshot['currentIndex'] as int,
      mode: PlaybackMode.shuffle,
      order: order,
      cursor: snapshot['cursor'] as int,
    );
    expect(restored.current?.id, 't600');
  });

  test('播放快照：可选保存队列来源标识且兼容旧快照', () {
    final snapshot = buildPlaybackSnapshot(
      tracks: _tracks(3),
      currentIndex: 1,
      mode: PlaybackMode.shuffle,
      order: const [1, 0, 2],
      cursor: 0,
      position: Duration.zero,
      queueSource: '{"lang":["华语"]}',
    );
    expect(snapshot['queue_source'], '{"lang":["华语"]}');
    expect(snapshot['source_tracked'], isTrue);

    final legacy = buildPlaybackSnapshot(
      tracks: _tracks(3),
      currentIndex: 1,
      mode: PlaybackMode.shuffle,
      order: const [1, 0, 2],
      cursor: 0,
      position: Duration.zero,
    );
    expect(legacy.containsKey('queue_source'), isFalse);
    expect(legacy['source_tracked'], isTrue);
  });

  test('播放快照：小队列全量保存并兼容旧字段', () {
    final tracks = _tracks(10);
    final snapshot = buildPlaybackSnapshot(
      tracks: tracks,
      currentIndex: 3,
      mode: PlaybackMode.loopOne,
      order: const [],
      cursor: 0,
      position: const Duration(milliseconds: 500),
    );
    expect((snapshot['tracks'] as List).length, 10);
    expect(snapshot['currentIndex'], 3);
    expect(snapshot['mode'], 'loopOne');
    expect(snapshot['cursor'], 3);
    expect((snapshot['order'] as List).length, 10);
  });
}
