import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/app_controller.dart';
import 'package:music_app/ui/player_bar.dart';
import 'package:music_app/ui/theme.dart';

Track _track() => Track(
      id: 't1',
      title: '歌名',
      artist: '歌手',
      ext: 'mp3',
    );

void main() {
  testWidgets('当前播放曲目的收藏按钮支持收藏与取消收藏', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    final track = _track();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: Center(
            child: FavoriteIconButton(controller: controller, track: track),
          ),
        ),
      ),
    );

    expect(find.byIcon(Icons.favorite_border_rounded), findsOneWidget);
    expect(find.byTooltip('收藏'), findsOneWidget);

    await tester.tap(find.byTooltip('收藏'));
    await tester.pumpAndSettle();
    expect(controller.isFavorite(track.id), isTrue);
    expect(find.byIcon(Icons.favorite_rounded), findsOneWidget);
    expect(find.byTooltip('取消收藏'), findsOneWidget);

    await tester.tap(find.byTooltip('取消收藏'));
    await tester.pumpAndSettle();
    expect(controller.isFavorite(track.id), isFalse);
    expect(find.byIcon(Icons.favorite_border_rounded), findsOneWidget);
  });
}
