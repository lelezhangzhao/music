import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music_app/services/app_controller.dart';
import 'package:music_app/ui/login_page.dart';
import 'package:music_app/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('登录页正常渲染输入框与登录按钮，主题构建无异常', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final controller = AppController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: LoginPage(controller: controller),
      ),
    );
    await tester.pump();

    expect(find.text('本地曲库'), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(3));
    expect(find.widgetWithText(FilledButton, '连接并登录'), findsOneWidget);
  });
}
