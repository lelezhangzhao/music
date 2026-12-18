import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/app_controller.dart';
import 'package:music_app/services/daily_recommend.dart';
import 'package:music_app/ui/daily_recommend_page.dart';
import 'package:music_app/ui/player_bar.dart';
import 'package:music_app/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

Track _track(String id) => Track(
      id: id,
      title: '歌曲$id',
      artist: '歌手$id',
      album: '专辑$id',
      ext: 'mp3',
    );

List<Track> _tracks(int count, {String prefix = 't'}) => [
      for (var i = 0; i < count; i++) _track('$prefix$i'),
    ];

String _cacheJson({required String date, required List<Track> tracks}) =>
    jsonEncode({
      'date': date,
      'generated_at': 1,
      'tracks': tracks.map((t) => t.toJson()).toList(),
      'recent_dates': {
        date: tracks.map((t) => t.id).toList(),
      },
    });

Future<void> _pumpPage(WidgetTester tester, Widget page) async {
  tester.view.physicalSize = const Size(800, 4000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(theme: buildAppTheme(), home: page),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('注入 loader 返回 30 首：日期副标题、30 个列表项、无 PlayerBar', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    final tracks = _tracks(30);
    await _pumpPage(
      tester,
      DailyRecommendPage(
        controller: controller,
        loader: () async =>
            DailyRecommendState(tracks: tracks, date: '2026-12-18'),
        onPlay: (_, __) async {},
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('每日推荐'), findsOneWidget);
    expect(find.text('2026-12-18 · 根据你的听歌风格生成'), findsOneWidget);
    for (var i = 0; i < 30; i++) {
      expect(
        find.byKey(ValueKey('daily-recommend-item-$i')),
        findsOneWidget,
        reason: 'item $i',
      );
    }
    expect(find.text('歌曲t0'), findsOneWidget);
    expect(find.text('歌手t0 · 专辑t0'), findsOneWidget);
    expect(find.byKey(const ValueKey('daily-recommend-play-all')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('daily-recommend-stale-banner')),
        findsNothing);
    expect(find.text('正在为你挑选今天的 30 首…'), findsNothing);
    // AppController() 未 init：player == null 时正常渲染、无 PlayerBar 且不崩溃
    expect(controller.player, isNull);
    expect(find.byType(PlayerBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点第 2 项从 index 1 起播，点「播放全部」从 index 0 起播', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    final tracks = _tracks(30);
    final playedTracks = <List<Track>>[];
    final playedIndexes = <int>[];
    await _pumpPage(
      tester,
      DailyRecommendPage(
        controller: controller,
        loader: () async =>
            DailyRecommendState(tracks: tracks, date: '2026-12-18'),
        onPlay: (list, index) async {
          playedTracks.add(list);
          playedIndexes.add(index);
        },
      ),
    );
    await tester.pumpAndSettle();

    final playAll = find.byKey(const ValueKey('daily-recommend-play-all'));
    expect(playAll, findsOneWidget);
    expect(tester.widget<TextButton>(playAll).onPressed, isNotNull);

    await tester.tap(find.byKey(const ValueKey('daily-recommend-item-1')));
    await tester.pump();
    expect(playedIndexes, [1]);
    expect(playedTracks.single, hasLength(30));
    expect(
      playedTracks.single.map((t) => t.id).toList(),
      tracks.map((t) => t.id).toList(),
    );

    await tester.tap(playAll);
    await tester.pump();
    expect(playedIndexes, [1, 0]);
    expect(playedTracks.last, hasLength(30));
  });

  testWidgets('loader 未完成时显示加载文案，加载期间「播放全部」禁用', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    final completer = Completer<DailyRecommendState>();
    await _pumpPage(
      tester,
      DailyRecommendPage(
        controller: controller,
        loader: () => completer.future,
        onPlay: (_, __) async {},
      ),
    );

    expect(find.text('正在为你挑选今天的 30 首…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('根据你的听歌风格 · 每日 30 首'), findsOneWidget);
    final playAll =
        tester.widget<TextButton>(find.byKey(const ValueKey('daily-recommend-play-all')));
    expect(playAll.onPressed, isNull);

    completer.complete(
      DailyRecommendState(tracks: _tracks(3), date: '2026-12-18'),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('正在为你挑选今天的 30 首…'), findsNothing);
    expect(find.byKey(const ValueKey('daily-recommend-item-0')), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(
              find.byKey(const ValueKey('daily-recommend-play-all')))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('loader 抛错显示「加载失败」+ 重试，点击重试第 2 次调用成功渲染', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    var calls = 0;
    final tracks = _tracks(5);
    await _pumpPage(
      tester,
      DailyRecommendPage(
        controller: controller,
        loader: () async {
          calls++;
          if (calls == 1) throw StateError('网络不可用');
          return DailyRecommendState(tracks: tracks, date: '2026-12-18');
        },
        onPlay: (_, __) async {},
      ),
    );
    await tester.pumpAndSettle();

    expect(calls, 1);
    expect(find.text('加载失败'), findsOneWidget);
    expect(find.textContaining('网络不可用'), findsOneWidget);
    expect(find.byKey(const ValueKey('daily-recommend-retry')), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(
              find.byKey(const ValueKey('daily-recommend-play-all')))
          .onPressed,
      isNull,
    );

    await tester.tap(find.byKey(const ValueKey('daily-recommend-retry')));
    await tester.pump();
    await tester.pump();

    expect(calls, 2);
    expect(find.text('加载失败'), findsNothing);
    expect(find.byKey(const ValueKey('daily-recommend-item-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('daily-recommend-item-4')), findsOneWidget);
  });

  testWidgets('stale:true 显示横幅「今日更新失败，展示 12-17 的推荐」', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    await _pumpPage(
      tester,
      DailyRecommendPage(
        controller: controller,
        loader: () async => DailyRecommendState(
          tracks: _tracks(3, prefix: 'old'),
          date: '2026-12-17',
          stale: true,
        ),
        onPlay: (_, __) async {},
      ),
    );
    await tester.pumpAndSettle();

    final banner = find.byKey(const ValueKey('daily-recommend-stale-banner'));
    expect(banner, findsOneWidget);
    expect(
      find.descendant(of: banner, matching: find.textContaining('今日更新失败')),
      findsOneWidget,
    );
    expect(find.text('今日更新失败，展示 12-17 的推荐'), findsOneWidget);
    expect(find.text('2026-12-17 · 根据你的听歌风格生成'), findsOneWidget);
  });

  testWidgets('stale 横幅日期短串原样展示', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    await _pumpPage(
      tester,
      DailyRecommendPage(
        controller: controller,
        loader: () async => DailyRecommendState(
          tracks: _tracks(1),
          date: '12-17',
          stale: true,
        ),
        onPlay: (_, __) async {},
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('今日更新失败，展示 12-17 的推荐'), findsOneWidget);
  });

  testWidgets('coldStart:true 副标题提示听歌记录还少', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    await _pumpPage(
      tester,
      DailyRecommendPage(
        controller: controller,
        loader: () async => DailyRecommendState(
          tracks: _tracks(3),
          date: '2026-12-18',
          coldStart: true,
        ),
        onPlay: (_, __) async {},
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('2026-12-18 · 听歌记录还少，先随机推荐，多听会越来越准'),
      findsOneWidget,
    );
  });

  testWidgets('空 tracks 显示「曲库里还没有可推荐的歌曲」且「播放全部」禁用', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    await _pumpPage(
      tester,
      DailyRecommendPage(
        controller: controller,
        loader: () async => const DailyRecommendState(
          tracks: <Track>[],
          date: '2026-12-18',
        ),
        onPlay: (_, __) async {},
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('曲库里还没有可推荐的歌曲'), findsOneWidget);
    expect(find.byKey(const ValueKey('daily-recommend-item-0')), findsNothing);
    expect(
      tester
          .widget<TextButton>(
              find.byKey(const ValueKey('daily-recommend-play-all')))
          .onPressed,
      isNull,
    );
  });

  testWidgets('真实模式：controller.prefs 命中今日缓存 → peekToday 首帧直接展示，无 loading 闪动', (tester) async {
    final today = dailyDateKey(DateTime.now());
    final cached = _tracks(3, prefix: 'cache');
    SharedPreferences.setMockInitialValues(<String, Object>{
      dailyRecommendCacheKey('', ''): _cacheJson(date: today, tracks: cached),
    });
    final controller = AppController();
    addTearDown(controller.dispose);
    await controller.init();
    expect(controller.prefs, isNotNull);

    await _pumpPage(tester, DailyRecommendPage(controller: controller));

    // 首帧（pumpWidget 后）即应展示缓存列表，不出现加载文案/错误
    expect(find.text('正在为你挑选今天的 30 首…'), findsNothing);
    expect(find.text('加载失败'), findsNothing);
    expect(find.byKey(const ValueKey('daily-recommend-item-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('daily-recommend-item-2')), findsOneWidget);
    expect(find.text('歌曲cache0'), findsOneWidget);
    // 空收藏/空历史 → coldStart 副标题
    expect(
      find.text('$today · 听歌记录还少，先随机推荐，多听会越来越准'),
      findsOneWidget,
    );

    await tester.pump();
    expect(find.text('正在为你挑选今天的 30 首…'), findsNothing);
    expect(find.byKey(const ValueKey('daily-recommend-item-0')), findsOneWidget);
  });

  testWidgets('真实模式：controller.prefs 可用但无缓存 → service.load 失败显示错误态与重试', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final controller = AppController();
    addTearDown(controller.dispose);
    await controller.init();
    expect(controller.prefs, isNotNull);

    await _pumpPage(tester, DailyRecommendPage(controller: controller));
    await tester.pumpAndSettle();

    expect(find.text('加载失败'), findsOneWidget);
    expect(find.textContaining('尚未登录'), findsOneWidget);
    expect(find.byKey(const ValueKey('daily-recommend-retry')), findsOneWidget);
  });

  testWidgets('真实模式：controller.prefs 为 null 时懒取 SharedPreferences 加载，player==null 点击不崩溃', (tester) async {
    final today = dailyDateKey(DateTime.now());
    final cached = _tracks(2, prefix: 'lazy');
    SharedPreferences.setMockInitialValues(<String, Object>{
      dailyRecommendCacheKey('', ''): _cacheJson(date: today, tracks: cached),
    });
    final controller = AppController();
    addTearDown(controller.dispose);
    expect(controller.prefs, isNull);

    await _pumpPage(tester, DailyRecommendPage(controller: controller));
    await tester.pumpAndSettle();

    expect(find.text('加载失败'), findsNothing);
    expect(find.byKey(const ValueKey('daily-recommend-item-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('daily-recommend-item-1')), findsOneWidget);

    // 未注入 onPlay 且 player == null：点击列表项不崩溃
    await tester.tap(find.byKey(const ValueKey('daily-recommend-item-0')));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
