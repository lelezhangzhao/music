import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music_app/services/app_controller.dart';
import 'package:music_app/ui/profile_drawer.dart';
import 'package:music_app/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('侧边栏「常用功能」首行是「每日推荐」，点击触发 ProfileAction.dailyRecommend', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final controller = AppController();
    addTearDown(controller.dispose);
    final actions = <ProfileAction>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: ProfileDrawer(
            controller: controller,
            onAction: actions.add,
            onClose: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('每日推荐'), findsOneWidget);
    expect(find.text('根据你的听歌风格 · 每日 30 首'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('每日推荐')).dy,
      lessThan(tester.getTopLeft(find.text('我的收藏').last).dy),
    );
    expect(actions, isEmpty);

    await tester.tap(find.text('每日推荐'));
    await tester.pump();
    expect(actions, [ProfileAction.dailyRecommend]);
  });

  testWidgets('「每日推荐」位于「常用功能」卡片中「我的收藏」之前', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final controller = AppController();
    addTearDown(controller.dispose);
    final actions = <ProfileAction>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: ProfileDrawer(
            controller: controller,
            onAction: actions.add,
            onClose: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    // 常用功能卡片内：每日推荐在播放记录之前，播放记录在我的收藏之后（沿用既有顺序）
    final dailyTop = tester.getTopLeft(find.text('每日推荐')).dy;
    final historyTop = tester.getTopLeft(find.text('播放记录')).dy;
    final favoritesActionTop = tester.getTopLeft(find.text('我的收藏').last).dy;
    expect(dailyTop, lessThan(historyTop));
    expect(dailyTop, lessThan(favoritesActionTop));
    expect(
      ProfileAction.values,
      contains(ProfileAction.dailyRecommend),
    );
  });
}
