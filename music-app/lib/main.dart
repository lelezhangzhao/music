import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'services/app_controller.dart';
import 'services/media/media_session.dart';
import 'services/widget_sync.dart';
import 'ui/home_page.dart';
import 'ui/login_page.dart';
import 'ui/route_observer.dart';
import 'ui/theme.dart';
import 'ui/update_prompt_host.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final mediaSession = await initMediaSession();
  // AppController / WidgetSync 的生命周期跟随 FlutterEngine 而非 Widget 树：
  // 小部件冷启动会拉起无 UI 的 headless FlutterEngine，不经过 Widget.initState，
  // 必须在 runApp 之前完成创建并启动 init()，才能消费小部件待处理指令。
  final controller = AppController(mediaSession: mediaSession);
  final widgetSync = WidgetSync(controller);
  unawaited(controller.init());
  runApp(MusicApp(controller: controller, widgetSync: widgetSync));
}

class MusicApp extends StatelessWidget {
  const MusicApp({
    super.key,
    required this.controller,
    required this.widgetSync,
  });

  final AppController controller;

  /// 由 main() 持有，不随 Widget 树销毁而 dispose（UI 销毁不代表引擎退出）。
  final WidgetSync widgetSync;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '本地曲库',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      navigatorObservers: [appRouteObserver],
      home: UpdatePromptHost(
        controller: controller,
        child: AnimatedBuilder(
          animation: controller,
          builder: (context, _) {
            if (controller.initializing) {
              return const _SplashScreen();
            }
            if (!controller.loggedIn) {
              return LoginPage(controller: controller);
            }
            return HomePage(
              key: ValueKey<int>(controller.sessionKey),
              controller: controller,
            );
          },
        ),
      ),
    );
  }
}

class _SplashScreen extends StatelessWidget {
  const _SplashScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: Image.asset(
                'assets/logo.png',
                width: 72,
                height: 72,
                fit: BoxFit.cover,
              ),
            ),
            const SizedBox(height: 20),
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(
                strokeWidth: 2.2,
                color: AppColors.accent,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
