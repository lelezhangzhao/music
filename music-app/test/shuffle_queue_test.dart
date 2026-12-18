import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/play_queue.dart';
import 'package:music_app/services/shuffle_queue.dart';

List<Track> _tracks(int count, {String prefix = 't'}) => List<Track>.generate(
      count,
      (i) => Track(
        id: '$prefix$i',
        title: 'Track $i',
        artist: 'Artist ${i % 10}',
        ext: 'mp3',
      ),
    );

class _FakeTarget implements ShuffleQueueTarget {
  _FakeTarget({
    required List<Track> tracks,
    required int index,
    required this.source,
    this.sourceTracked = true,
  }) : queue = PlaybackQueue(mode: PlaybackMode.shuffle, random: Random(7)) {
    queue.setQueue(tracks, index);
  }

  final PlaybackQueue queue;
  String? source;
  bool sourceTracked;
  int expandCalls = 0;

  @override
  String? get queueSource => source;

  @override
  bool get queueSourceTracked => sourceTracked;

  @override
  int get queueLength => queue.length;

  @override
  Track? get current => queue.current;

  @override
  bool expandQueue(
    List<Track> tracks, {
    String? keepTrackId,
    String? source,
    bool adopt = false,
  }) {
    expandCalls++;
    final canAdopt = adopt && this.source == null && !sourceTracked;
    if (source != this.source && !canAdopt) return false;
    final replaced =
        queue.replaceTracks(tracks, keepTrackId ?? current?.id ?? '');
    if (!replaced) return false;
    this.source = source;
    sourceTracked = true;
    return true;
  }
}

TrackPage _pageOf(List<Track> all, int limit, int offset) {
  final end = (offset + limit).clamp(0, all.length);
  final start = offset.clamp(0, all.length);
  return TrackPage(
    tracks: start >= end ? const <Track>[] : all.sublist(start, end),
    total: all.length,
    limit: limit,
    offset: offset,
    agent: null,
  );
}

void main() {
  test('filterQueueSource 对参数 key 与列表顺序稳定，并区分不同筛选', () {
    final a = filterQueueSource({
      'lang': ['华语', '欧美'],
      'ids': 'b,a',
      'sort': 'title',
    });
    final b = filterQueueSource({
      'sort': 'title',
      'ids': 'b,a',
      'lang': ['欧美', '华语'],
    });
    expect(a, b);
    expect(
      a,
      isNot(filterQueueSource({
        'lang': ['华语'],
        'ids': 'b,a',
        'sort': 'title',
      })),
    );
  });

  test('随机队列扩展：分页拉取当前筛选全量曲目并保持当前曲目为首', () async {
    final all = _tracks(120);
    final target = _FakeTarget(
      tracks: all.sublist(0, 20),
      index: 5,
      source: 'filter-A',
    );
    final loader = ShuffleQueueLoader(pageSize: 50, concurrency: 3);
    final requestedOffsets = <int>[];

    final expanded = await loader.expand(
      target: target,
      source: 'filter-A',
      expectedTotal: all.length,
      fetchPage: (limit, offset) async {
        requestedOffsets.add(offset);
        return _pageOf(all, limit, offset);
      },
      isCurrent: () => true,
    );

    expect(expanded, isTrue);
    expect(target.queue.length, 120);
    expect(target.current?.id, 't5');
    expect(target.queue.order.toSet().length, 120);
    expect(target.queue.order.first, 5);
    expect(target.queue.cursor, 0);
    expect(requestedOffsets.toSet(), {0, 50, 100});
  });

  test('队列已覆盖全部曲目或来源不匹配时不拉取', () async {
    final all = _tracks(30);
    final target = _FakeTarget(tracks: all, index: 3, source: 'filter-A');
    final loader = ShuffleQueueLoader(pageSize: 50);
    var fetchCalls = 0;

    Future<bool> run(String source, int expectedTotal) => loader.expand(
          target: target,
          source: source,
          expectedTotal: expectedTotal,
          fetchPage: (limit, offset) async {
            fetchCalls++;
            return _pageOf(all, limit, offset);
          },
          isCurrent: () => true,
        );

    expect(await run('filter-A', 20), isFalse);
    expect(fetchCalls, 0);
    expect(target.expandCalls, 0);

    expect(await run('filter-B', 30), isFalse);
    expect(fetchCalls, 0);
    expect(target.expandCalls, 0);
  });

  test('拉取失败或筛选切换时保留原队列', () async {
    final all = _tracks(80);
    final target = _FakeTarget(
      tracks: all.sublist(0, 10),
      index: 2,
      source: 'filter-A',
    );
    final loader = ShuffleQueueLoader(pageSize: 50, maxAttempts: 1);

    final failed = await loader.expand(
      target: target,
      source: 'filter-A',
      expectedTotal: all.length,
      fetchPage: (limit, offset) async => throw Exception('network'),
      isCurrent: () => true,
    );
    expect(failed, isFalse);
    expect(target.queue.length, 10);
    expect(target.current?.id, 't2');
    expect(target.expandCalls, 0);

    // 筛选条件已切换：已返回的分页也不再应用。
    final canceled = await loader.expand(
      target: target,
      source: 'filter-A',
      expectedTotal: all.length,
      fetchPage: (limit, offset) async => _pageOf(all, limit, offset),
      isCurrent: () => false,
    );
    expect(canceled, isFalse);
    expect(target.queue.length, 10);
    expect(target.current?.id, 't2');
    expect(target.expandCalls, 0);

    // 失败后可重试：loading 状态已清理。
    final retried = await loader.expand(
      target: target,
      source: 'filter-A',
      expectedTotal: all.length,
      fetchPage: (limit, offset) async => _pageOf(all, limit, offset),
      isCurrent: () => true,
    );
    expect(retried, isTrue);
    expect(target.queue.length, 80);
    expect(target.current?.id, 't2');
  });

  test('旧版本快照未记录来源的队列可通过 adopt 归属到当前筛选并补全', () async {
    final all = _tracks(80);
    final legacy = _FakeTarget(
      tracks: all.sublist(0, 10),
      index: 4,
      source: null,
      sourceTracked: false,
    );
    final loader = ShuffleQueueLoader(pageSize: 50);

    Future<bool> run({required bool adopt}) => loader.expand(
          target: legacy,
          source: 'filter-A',
          expectedTotal: all.length,
          adopt: adopt,
          fetchPage: (limit, offset) async => _pageOf(all, limit, offset),
          isCurrent: () => true,
        );

    // 不开启 adopt 时不会接管非当前来源的队列。
    expect(await run(adopt: false), isFalse);
    expect(legacy.queue.length, 10);
    expect(legacy.source, isNull);

    expect(await run(adopt: true), isTrue);
    expect(legacy.queue.length, 80);
    expect(legacy.current?.id, 't4');
    expect(legacy.source, 'filter-A');
    expect(legacy.sourceTracked, isTrue);

    // 已记录来源的其它来源队列不能再被 adopt 接管。
    final other = _FakeTarget(
      tracks: all.sublist(0, 10),
      index: 1,
      source: null,
      sourceTracked: true,
    );
    final adopted = await loader.expand(
      target: other,
      source: 'filter-A',
      expectedTotal: all.length,
      adopt: true,
      fetchPage: (limit, offset) async => _pageOf(all, limit, offset),
      isCurrent: () => true,
    );
    expect(adopted, isFalse);
    expect(other.queue.length, 10);
  });

  test('同一来源并发扩展只拉取一次', () async {
    final all = _tracks(60);
    final target = _FakeTarget(
      tracks: all.sublist(0, 10),
      index: 1,
      source: 'filter-A',
    );
    final loader = ShuffleQueueLoader(pageSize: 50);
    final gate = Completer<void>();
    var fetchCalls = 0;

    Future<TrackPage> fetch(int limit, int offset) async {
      fetchCalls++;
      await gate.future;
      return _pageOf(all, limit, offset);
    }

    final first = loader.expand(
      target: target,
      source: 'filter-A',
      expectedTotal: all.length,
      fetchPage: fetch,
      isCurrent: () => true,
    );
    expect(loader.isLoading('filter-A'), isTrue);
    final second = await loader.expand(
      target: target,
      source: 'filter-A',
      expectedTotal: all.length,
      fetchPage: fetch,
      isCurrent: () => true,
    );
    expect(second, isFalse);
    expect(fetchCalls, 1);

    gate.complete();
    expect(await first, isTrue);
    expect(target.queue.length, 60);
    expect(loader.isLoading('filter-A'), isFalse);
  });
}
