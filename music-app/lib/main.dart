import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'services/app_controller.dart';
import 'services/media/media_session.dart';
import 'services/widget_sync.dart';
import 'ui/home_page.dart';
import 'ui/login_page.dart';
import 'ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final mediaSession = await initMediaSession();
  runApp(MusicApp(mediaSession: mediaSession));
}

class MusicApp extends StatefulWidget {
  const MusicApp({super.key, this.mediaSession});

  final MediaSessionHandle? mediaSession;

  @override
  State<MusicApp> createState() => _MusicAppState();
}

class _MusicAppState extends State<MusicApp> {
  late final AppController _controller;
  late final WidgetSync _widgetSync;

  @override
  void initState() {
    super.initState();
    _controller = AppController(mediaSession: widget.mediaSession);
    _widgetSync = WidgetSync(_controller);
    unawaited(_controller.init());
  }

  @override
  void dispose() {
    _widgetSync.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '本地曲库',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      home: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          if (_controller.initializing) {
            return const _SplashScreen();
          }
          if (!_controller.loggedIn) {
            return LoginPage(controller: _controller);
          }
          return HomePage(
            key: ValueKey<int>(_controller.sessionKey),
            controller: _controller,
          );
        },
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
