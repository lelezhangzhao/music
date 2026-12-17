import '../player_controller.dart';

/// 系统媒体会话（Android 通知栏媒体卡片 / 锁屏 / 耳机按键）的抽象句柄。
/// 非 Android 平台为空实现。
abstract class MediaSessionHandle {
  /// 绑定当前会话的播放器控制器，并同步一次当前播放状态。
  void attach(PlayerController player);

  /// 解除绑定并清空通知栏媒体卡片。
  void detach();
}
