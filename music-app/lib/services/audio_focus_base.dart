/// 音频中断类型：暂停、压低音量（duck）或未知（永久失去焦点）。
enum AudioFocusInterruptionType { pause, duck, unknown }

/// 音频焦点与 becoming-noisy 协调器抽象：
/// 原生端通过 audio_session 监听系统音频焦点中断与耳机拔出事件。
abstract class AudioFocusCoordinator {
  /// 绑定事件回调；重复调用应幂等。
  Future<void> attach({
    required void Function(bool begin, AudioFocusInterruptionType type)
        onInterruption,
    required void Function() onBecomingNoisy,
  });

  /// 主动申请/释放音频焦点。
  Future<void> setActive(bool active);

  /// 释放订阅与焦点。
  Future<void> dispose();
}
