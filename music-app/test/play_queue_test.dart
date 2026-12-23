import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/play_queue.dart';

List<Track> _tracks(int count) => List<Track>.generate(
      count,
      (i) => Track(
        id: 't$i',
        title: 'Track $i',
        artist: 'Artist',
        ext: 'mp3',
      ),
    );

void main() {
  test('parsePlaybackMode 与模式轮换', () {
    expect(parsePlaybackMode(null), PlaybackMode.sequential);
    expect(parsePlaybackMode('unknown'), PlaybackMode.sequential);
    expect(parsePlaybackMode('shuffle'), PlaybackMode.shuffle);
    expect(parsePlaybackMode('loopOne'), PlaybackMode.loopOne);
    expect(PlaybackMode.sequential.label, '连续播放');
    expect(PlaybackMode.sequential.next, PlaybackMode.shuffle);
    expect(PlaybackMode.shuffle.next, PlaybackMode.loopOne);
    expect(PlaybackMode.loopOne.next, PlaybackMode.sequential);
  });

  test('连续播放：自动播完到末尾停止，手动切换两端循环', () {
    final queue = PlaybackQueue();
    queue.setQueue(_tracks(3), 0);
    expect(queue.current?.id, 't0');
    expect(queue.advanceOnComplete(), 1);
    expect(queue.current?.id, 't1');
    expect(queue.advanceOnComplete(), 2);
    expect(queue.current?.id, 't2');
    expect(queue.advanceOnComplete(), isNull);
    expect(queue.current?.id, 't2');

    expect(queue.nextManual(), 0);
    expect(queue.current?.id, 't0');
    expect(queue.previousManual(), 2);
    expect(queue.current?.id, 't2');
    expect(queue.upcoming(limit: 8), isEmpty);
  });

  test('peekNext 按当前模式返回自动播完后的下一首', () {
    final sequential = PlaybackQueue();
    sequential.setQueue(_tracks(3), 0);
    expect(sequential.peekNext()?.id, 't1');
    sequential.advanceOnComplete();
    sequential.advanceOnComplete();
    expect(sequential.peekNext(), isNull);

    final loopOne = PlaybackQueue(mode: PlaybackMode.loopOne);
    loopOne.setQueue(_tracks(3), 0);
    expect(loopOne.peekNext(), isNull);

    final shuffle =
        PlaybackQueue(mode: PlaybackMode.shuffle, random: Random(7));
    shuffle.setQueue(_tracks(4), 1);
    expect(shuffle.peekNext()?.id, 't${shuffle.order[1]}');
    while (shuffle.cursor < shuffle.order.length - 1) {
      shuffle.advanceOnComplete();
    }
    // 轮末下一轮首曲尚未确定，不预取
    expect(shuffle.peekNext(), isNull);
  });

  test('单曲循环：自动播完返回当前曲，手动切歌仍可换歌', () {
    final queue = PlaybackQueue(mode: PlaybackMode.loopOne);
    queue.setQueue(_tracks(3), 1);
    expect(queue.advanceOnComplete(), 1);
    expect(queue.current?.id, 't1');
    expect(queue.nextManual(), 2);
    expect(queue.current?.id, 't2');
    expect(queue.previousManual(), 1);
  });

  test('随机播放：一轮不重复，轮末重洗且首曲不同于上轮末曲', () {
    final queue = PlaybackQueue(mode: PlaybackMode.shuffle, random: Random(7));
    queue.setQueue(_tracks(12), 4);
    expect(queue.order.length, 12);
    expect(queue.order.toSet().length, 12);
    expect(queue.order.first, 4);
    expect(queue.current?.id, 't4');

    final firstRound = <int>[queue.currentIndex];
    for (var i = 1; i < 12; i++) {
      final next = queue.advanceOnComplete();
      expect(next, isNotNull);
      firstRound.add(next!);
    }
    expect(firstRound.toSet().length, 12);
    final lastOfFirst = firstRound.last;

    // 轮末自动开始新一轮
    final firstOfSecond = queue.advanceOnComplete();
    expect(firstOfSecond, isNotNull);
    expect(firstOfSecond, isNot(lastOfFirst));
    final secondRound = <int>[firstOfSecond!];
    for (var i = 1; i < 12; i++) {
      secondRound.add(queue.advanceOnComplete()!);
    }
    expect(secondRound.toSet().length, 12);
  });

  test('随机播放：上一首按本轮顺序回退，轮首返回 null', () {
    final queue = PlaybackQueue(mode: PlaybackMode.shuffle, random: Random(3));
    queue.setQueue(_tracks(6), 2);
    expect(queue.previousManual(), isNull);
    final firstOrder = List<int>.from(queue.order);
    final next = queue.nextManual();
    expect(next, firstOrder[1]);
    expect(queue.previousManual(), firstOrder[0]);
    expect(queue.currentIndex, firstOrder[0]);
  });

  test('切换模式保留当前曲目并重建顺序', () {
    final queue = PlaybackQueue(random: Random(5));
    queue.setQueue(_tracks(5), 2);
    queue.setMode(PlaybackMode.shuffle);
    expect(queue.currentIndex, 2);
    expect(queue.order.first, 2);
    expect(queue.cursor, 0);
    queue.nextManual();
    final shuffledCurrent = queue.currentIndex;
    queue.setMode(PlaybackMode.sequential);
    expect(queue.currentIndex, shuffledCurrent);
    expect(queue.order, [0, 1, 2, 3, 4]);
    expect(queue.cursor, shuffledCurrent);
    queue.setMode(PlaybackMode.loopOne);
    expect(queue.currentIndex, shuffledCurrent);
  });

  test('replaceTracks 用完整列表替换队列并保持当前曲目随机顺序', () {
    final queue = PlaybackQueue(mode: PlaybackMode.shuffle, random: Random(11));
    queue.setQueue(_tracks(6), 4);
    final full = _tracks(50);

    expect(queue.replaceTracks(full, 't4'), isTrue);
    expect(queue.length, 50);
    expect(queue.current?.id, 't4');
    expect(queue.currentIndex, 4);
    expect(queue.cursor, 0);
    expect(queue.order.length, 50);
    expect(queue.order.toSet().length, 50);
    expect(queue.order.first, 4);

    // 曲目不在新列表中时保持失败且不改动原队列。
    expect(queue.replaceTracks(full, 'missing'), isFalse);
    expect(queue.length, 50);
    expect(queue.current?.id, 't4');
  });

  test('bindTracks 保留仍在列表中的当前曲目并重洗', () {
    final queue = PlaybackQueue(mode: PlaybackMode.shuffle, random: Random(13));
    queue.setQueue(_tracks(4), 1);
    final next = _tracks(20);

    expect(queue.bindTracks(next, keepTrackId: 't1'), isTrue);
    expect(queue.length, 20);
    expect(queue.current?.id, 't1');
    expect(queue.currentIndex, 1);
    expect(queue.order.length, 20);
    expect(queue.order.toSet().length, 20);
    expect(queue.order.first, 1);
    expect(queue.cursor, 0);
  });

  test('bindTracks 当前曲目不在新列表时按模式选曲', () {
    final favorites = <Track>[
      Track(id: 'f0', title: 'Fav 0', artist: 'A', ext: 'mp3'),
      Track(id: 'f1', title: 'Fav 1', artist: 'A', ext: 'mp3'),
      Track(id: 'f2', title: 'Fav 2', artist: 'A', ext: 'mp3'),
    ];

    final shuffle =
        PlaybackQueue(mode: PlaybackMode.shuffle, random: Random(17));
    shuffle.setQueue(_tracks(4), 2);
    expect(shuffle.bindTracks(favorites, keepTrackId: 't2'), isFalse);
    expect(shuffle.length, 3);
    expect(shuffle.tracks.map((t) => t.id).toSet(), {'f0', 'f1', 'f2'});
    expect(shuffle.order.toSet().length, 3);
    expect(shuffle.order.first, shuffle.currentIndex);
    expect(shuffle.cursor, 0);
    expect(
      favorites.map((t) => t.id),
      contains(shuffle.current?.id),
    );

    final sequential = PlaybackQueue();
    sequential.setQueue(_tracks(4), 2);
    expect(sequential.bindTracks(favorites, keepTrackId: 't2'), isFalse);
    expect(sequential.current?.id, 'f0');
    expect(sequential.order, [0, 1, 2]);
    expect(sequential.cursor, 0);
  });

  test('bindTracks 空列表会清空队列', () {
    final queue = PlaybackQueue(mode: PlaybackMode.shuffle);
    queue.setQueue(_tracks(3), 1);
    expect(queue.bindTracks(const <Track>[], keepTrackId: 't1'), isFalse);
    expect(queue.isEmpty, isTrue);
    expect(queue.current, isNull);
  });

  test('restore 校验随机顺序并同步 cursor', () {
    final queue = PlaybackQueue(random: Random(9));
    queue.restore(
      tracks: _tracks(4),
      currentIndex: 2,
      mode: PlaybackMode.shuffle,
      order: [3, 2, 0, 1],
      cursor: 0,
    );
    expect(queue.currentIndex, 2);
    expect(queue.cursor, 1);
    expect(queue.order, [3, 2, 0, 1]);
    expect(queue.nextManual(), 0);

    // 非法顺序回退重新洗牌
    queue.restore(
      tracks: _tracks(4),
      currentIndex: 1,
      mode: PlaybackMode.shuffle,
      order: [0, 0, 1, 2],
      cursor: 0,
    );
    expect(queue.current?.id, 't1');
    expect(queue.order.toSet().length, 4);
    expect(queue.order.first, 1);
  });

  test('upcoming 按当前模式返回后续曲目', () {
    final queue = PlaybackQueue();
    queue.setQueue(_tracks(5), 1);
    expect(queue.upcoming(limit: 2).map((t) => t.id), ['t2', 't3']);

    final shuffle = PlaybackQueue(mode: PlaybackMode.shuffle, random: Random(2));
    shuffle.setQueue(_tracks(5), 0);
    final order = shuffle.order;
    final expected = order.sublist(1, 4).map((i) => 't$i').toList();
    expect(shuffle.upcoming(limit: 3).map((t) => t.id), expected);
  });
}
