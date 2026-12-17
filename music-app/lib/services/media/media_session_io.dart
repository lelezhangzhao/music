import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'media_session_base.dart';
import 'music_audio_handler.dart';

/// 初始化 Android 系统媒体会话（audio_service）。
/// 仅 Android 生效；初始化失败时静默降级为无通知栏卡片，不影响播放。
Future<MediaSessionHandle?> initMediaSession() async {
  if (!Platform.isAndroid) return null;
  try {
    final artUri = await _prepareArtUri();
    return await AudioService.init<MusicAudioHandler>(
      builder: () => MusicAudioHandler(artUri: artUri),
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'com.localmusic.music_app.channel.audio',
        androidNotificationChannelName: '音乐播放',
        androidNotificationChannelDescription: '通知栏与锁屏显示正在播放的歌曲并支持播放控制',
        androidNotificationIcon: 'drawable/ic_stat_music',
        // 暂停后释放前台状态与唤醒锁降低耗电（Poweramp 场景由独立保活服务维持）。
        androidStopForegroundOnPause: true,
        fastForwardInterval: Duration(seconds: 10),
        rewindInterval: Duration(seconds: 10),
      ),
    );
  } catch (_) {
    return null;
  }
}

/// 曲库暂无专辑封面，把 App logo 复制为本地文件作为通知栏封面兜底
/// （audio_service 的 artUri 需要 file:// 等真实 URI，不能直接读 Flutter asset）。
Future<Uri?> _prepareArtUri() async {
  try {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/notif_art/logo.png');
    if (!await file.exists()) {
      await file.parent.create(recursive: true);
      final data = await rootBundle.load('assets/logo.png');
      await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
    }
    return Uri.file(file.path);
  } catch (_) {
    return null;
  }
}
