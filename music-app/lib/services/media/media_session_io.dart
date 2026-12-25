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
/// 文件名带资源内容指纹，升级更换 Logo 后 URI 随之变化，避免系统媒体卡片复用旧缓存。
Future<Uri?> _prepareArtUri() async {
  try {
    final dir = await getTemporaryDirectory();
    final artDir = Directory('${dir.path}/notif_art');
    final data = await rootBundle.load('assets/logo.png');
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final file = File('${artDir.path}/logo_${_logoFingerprint(bytes)}.png');
    if (!await file.exists()) {
      await artDir.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
    }
    // 清理旧版本留下的缓存图标
    await for (final entity in artDir.list()) {
      if (entity is File && entity.path != file.path) {
        try {
          await entity.delete();
        } catch (_) {}
      }
    }
    return Uri.file(file.path);
  } catch (_) {
    return null;
  }
}

String _logoFingerprint(List<int> bytes) {
  var hash = 0x811c9dc5;
  for (final byte in bytes) {
    hash ^= byte & 0xff;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}
