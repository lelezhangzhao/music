import 'dart:io';

import 'package:flutter/services.dart';

const MethodChannel _channel =
    MethodChannel('com.localmusic.music_app/notifications');

/// 当前系统是否允许本应用发送通知（Android 13+ 需 POST_NOTIFICATIONS 授权，
/// 低版本检查系统通知总开关）。
Future<bool> isNotificationEnabled() async {
  if (!Platform.isAndroid) return true;
  try {
    final enabled = await _channel.invokeMethod<bool>('isEnabled');
    return enabled ?? true;
  } catch (_) {
    return true;
  }
}

/// 打开系统里本应用的通知设置页，让用户手动允许通知。
Future<bool> openNotificationSettings() async {
  if (!Platform.isAndroid) return false;
  try {
    final opened = await _channel.invokeMethod<bool>('openSettings');
    return opened ?? false;
  } catch (_) {
    return false;
  }
}
