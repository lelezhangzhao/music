import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/models/track_filter.dart';
import 'package:music_app/services/app_controller.dart';
import 'package:music_app/ui/filter_sheet.dart';
import 'package:music_app/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 承载筛选面板「查看结果」弹出的筛选条件。
class _SheetHarness {
  TrackFilter? picked;
}

Future<_SheetHarness> _openSheet(
  WidgetTester tester, {
  required AppController controller,
  required TrackFilter filter,
  required Facets facets,
}) async {
  final harness = _SheetHarness();
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              harness.picked = await showFilterSheet(
                context,
                controller: controller,
                filter: filter,
                initialFacets: facets,
              );
            },
            child: const Text('打开筛选'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开筛选'));
  await tester.pumpAndSettle();
  return harness;
}

Future<void> _confirm(WidgetTester tester) async {
  await tester.tap(find.byType(FilledButton).last);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('旧曲库分面没有「轻音乐」时置灰不可选并提示', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);

    final harness = await _openSheet(
      tester,
      controller: controller,
      filter: TrackFilter.defaults(),
      facets: const Facets(
        langs: [
          FacetItem(value: '华语', count: 100),
          FacetItem(value: '英语', count: 80),
        ],
        total: 100,
      ),
    );

    expect(find.text('轻音乐'), findsOneWidget);
    expect(find.textContaining('当前曲库暂无「轻音乐」数据'), findsOneWidget);

    // 点击置灰的「轻音乐」不应被选中。
    await tester.tap(find.text('轻音乐'));
    await tester.pumpAndSettle();
    await _confirm(tester);

    expect(harness.picked, isNotNull);
    expect(harness.picked!.langs, {'华语'});
    expect(harness.picked!.toQuery()['lang'], ['华语']);
  });

  testWidgets('曲库已有「轻音乐」数据时可选并作为 lang 条件返回', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);

    final harness = await _openSheet(
      tester,
      controller: controller,
      filter: TrackFilter(langs: {'华语'}),
      facets: const Facets(
        langs: [
          FacetItem(value: '华语', count: 100),
          FacetItem(value: '轻音乐', count: 42),
        ],
        total: 142,
      ),
    );

    expect(find.textContaining('当前曲库暂无'), findsNothing);
    await tester.tap(find.text('轻音乐'));
    await tester.pumpAndSettle();
    await _confirm(tester);

    expect(harness.picked!.langs, {'华语', '轻音乐'});
    expect(harness.picked!.toQuery()['lang'], containsAll(['华语', '轻音乐']));
  });
}
