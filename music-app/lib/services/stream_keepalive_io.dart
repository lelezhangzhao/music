import 'dart:io';

import 'package:flutter/services.dart';

const MethodChannel _channel =
    MethodChannel('com.localmusic.music_app/stream_service');

/// 开启/关闭前台保活服务，使 App 切到后台（如使用 Poweramp 播放）时
/// 不被系统冻结，127.0.0.1 上的流代理可持续响应。
Future<void> setStreamKeepAliveEnabled(bool enabled) async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<bool>(enabled ? 'start' : 'stop');
  } catch (_) {
    // 忽略原生侧不可用/系统限制，下次回到 App 启动流程时会重试
  }
}
