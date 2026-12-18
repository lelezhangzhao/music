import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music_app/models/app_release.dart';
import 'package:music_app/ui/theme.dart';
import 'package:music_app/ui/update_dialogs.dart';

AppReleaseInfo _release() => const AppReleaseInfo(
      packageName: 'com.localmusic.music_app',
      versionCode: 23,
      versionName: '0.2.21',
      minSupportedVersionCode: 1,
      mandatory: false,
      apkUrl: '/api/v1/app/release/files/app-23.apk',
      apkSha256: '',
      apkSize: 1,
      signerSha256: '',
      notes: '服务端说明',
      publishedAt: '2026-12-18T00:00:00Z',
      patches: <AppPatchInfo>[],
    );

void main() {
  testWidgets('发现新版本弹窗展示 Release Note 并返回用户选择', (tester) async {
    String? result = 'unset';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () async {
                  result = await showUpdateAvailableDialog(
                    context,
                    release: _release(),
                    notes: '1. 新增更新提醒\n2. 展示 Release Note',
                  );
                },
                child: const Text('打开弹窗'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开弹窗'));
    await tester.pumpAndSettle();
    expect(find.text('发现新版本 v0.2.21'), findsOneWidget);
    expect(find.text('更新内容'), findsOneWidget);
    expect(find.text('1. 新增更新提醒\n2. 展示 Release Note'), findsOneWidget);

    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
    expect(result, 'later');

    await tester.tap(find.text('打开弹窗'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看更新'));
    await tester.pumpAndSettle();
    expect(result, 'open');
  });

  testWidgets('更新完成弹窗展示当前版本 Release Note', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () {
                  showWhatsNewDialog(
                    context,
                    versionCode: 23,
                    versionName: '0.2.21',
                    notes: '本次更新内容说明',
                  );
                },
                child: const Text('打开更新说明'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开更新说明'));
    await tester.pumpAndSettle();
    expect(find.text('已更新到 v0.2.21'), findsOneWidget);
    expect(find.text('版本号 23'), findsOneWidget);
    expect(find.text('本次更新内容说明'), findsOneWidget);

    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(find.text('已更新到 v0.2.21'), findsNothing);
  });
}
