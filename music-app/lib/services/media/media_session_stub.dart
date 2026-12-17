import 'media_session_base.dart';

/// 非 Android 平台不启用系统媒体会话。
Future<MediaSessionHandle?> initMediaSession() async => null;
