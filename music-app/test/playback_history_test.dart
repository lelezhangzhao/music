import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/playback_history.dart';
import 'package:music_app/ui/history_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

Track _track(String id, {String? title}) => Track(
      id: id,
      title: title ?? '歌$id',
      artist: '歌手',
      ext: 'mp3',
    );

Map<String, dynamic> _entryJson(Track track, DateTime playedAt) => {
      'track': track.toJson(),
      'played_at': playedAt.millisecondsSinceEpoch,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('按播放时间倒序，最新在最上面，同一曲目不重复', () {
    var now = DateTime(2026, 12, 17, 10, 0, 0);
    final history = PlaybackHistory(now: () => now);

    history.record(_track('a', title: 'A'));
    now = now.add(const Duration(minutes: 1));
    history.record(_track('b', title: 'B'));
    now = now.add(const Duration(minutes: 1));
    history.record(_track('c', title: 'C'));
    expect(history.entries.map((e) => e.track.id).toList(), ['c', 'b', 'a']);
    expect(history.tracks.map((t) => t.id).toList(), ['c', 'b', 'a']);

    // 再次播放 a：不新增重复记录，移动到最前并更新播放时间
    now = now.add(const Duration(minutes: 1));
    history.record(_track('a', title: 'A'));
    expect(history.length, 3);
    expect(history.entries.map((e) => e.track.id).toList(), ['a', 'c', 'b']);
    expect(history.entries.first.playedAt, now);
    expect(history.entries.where((e) => e.track.id == 'a').length, 1);
  });

  test('最多保留 100 条，超出后丢弃最旧记录', () {
    var now = DateTime(2026, 12, 17, 0, 0, 0);
    final history = PlaybackHistory(now: () {
      final t = now;
      now = now.add(const Duration(seconds: 1));
      return t;
    });

    for (var i = 0; i < 105; i++) {
      history.record(_track('t$i'));
    }
    expect(history.length, PlaybackHistory.maxEntries);
    expect(history.entries.first.track.id, 't104');
    expect(history.entries.last.track.id, 't5');
    expect(history.entries.any((e) => e.track.id == 't4'), isFalse);

    // 重新播放仍在记录中的旧曲目：回到最前，长度仍为 100
    history.record(_track('t5'));
    expect(history.length, 100);
    expect(history.entries.first.track.id, 't5');
    expect(history.entries.any((e) => e.track.id == 't0'), isFalse);
  });

  test('持久化到 SharedPreferences，重新加载后顺序与时间保持不变', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    var now = DateTime(2026, 12, 17, 12, 0, 0);
    final history = PlaybackHistory(
      prefs: prefs,
      now: () {
        final t = now;
        now = now.add(const Duration(minutes: 1));
        return t;
      },
    );

    history.record(_track('a', title: 'A'));
    history.record(_track('b', title: 'B'));
    history.record(_track('a', title: 'A'));
    await Future<void>.delayed(Duration.zero);

    final reloaded = PlaybackHistory(prefs: prefs);
    expect(reloaded.entries.map((e) => e.track.id).toList(), ['a', 'b']);
    expect(reloaded.entries.first.track.displayTitle, 'A');
    expect(reloaded.entries.first.playedAt, DateTime(2026, 12, 17, 12, 2, 0));
  });

  test('加载时容错：重复/乱序/无效数据自动整理并截断到 100 条', () async {
    final base = DateTime(2026, 12, 17, 0, 0, 0);
    final raw = <dynamic>[
      for (var i = 0; i < 120; i++)
        _entryJson(_track('t$i'), base.add(Duration(minutes: i))),
      // 重复的 t0，取更晚的播放时间
      _entryJson(_track('t0', title: 'A'), base.add(const Duration(minutes: 500))),
      {'track': {'id': ''}, 'played_at': 1},
      'bad',
    ];
    SharedPreferences.setMockInitialValues({
      PlaybackHistory.prefsKey: jsonEncode(raw),
    });
    final prefs = await SharedPreferences.getInstance();
    final history = PlaybackHistory(prefs: prefs);

    expect(history.length, PlaybackHistory.maxEntries);
    expect(history.entries.first.track.id, 't0');
    expect(history.entries.first.track.displayTitle, 'A');
    expect(history.entries.where((e) => e.track.id == 't0').length, 1);
    expect(history.entries[1].track.id, 't119');
    for (var i = 1; i < history.entries.length; i++) {
      expect(
        history.entries[i - 1].playedAt.isAfter(history.entries[i].playedAt),
        isTrue,
      );
    }
  });

  test('清空播放记录并移除持久化数据', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    final history = PlaybackHistory(prefs: prefs);
    history.record(_track('a'));
    await Future<void>.delayed(Duration.zero);
    expect(prefs.getString(PlaybackHistory.prefsKey), isNotNull);

    history.clear();
    await Future<void>.delayed(Duration.zero);
    expect(history.isEmpty, isTrue);
    expect(prefs.getString(PlaybackHistory.prefsKey), isNull);
    expect(PlaybackHistory(prefs: prefs).isEmpty, isTrue);
  });

  test('空曲目 id 不记录', () {
    final history = PlaybackHistory();
    history.record(const Track(id: '', title: '无', artist: '', ext: 'mp3'));
    expect(history.isEmpty, isTrue);
  });

  test('formatPlayedAt 按今天/昨天/同年/跨年格式化', () {
    final now = DateTime(2026, 12, 17, 15, 30);
    expect(
      formatPlayedAt(DateTime(2026, 12, 17, 9, 5), now: now),
      '今天 09:05',
    );
    expect(
      formatPlayedAt(DateTime(2026, 12, 16, 23, 59), now: now),
      '昨天 23:59',
    );
    expect(
      formatPlayedAt(DateTime(2026, 11, 2, 8, 0), now: now),
      '11-02 08:00',
    );
    expect(
      formatPlayedAt(DateTime(2025, 12, 16, 8, 0), now: now),
      '2025-12-16 08:00',
    );
  });
}
