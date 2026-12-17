import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';

import 'audio_focus_base.dart';

AudioFocusCoordinator createAudioFocusCoordinator() =>
    _AudioFocusCoordinatorIo();

class _AudioFocusCoordinatorIo implements AudioFocusCoordinator {
  static const Duration _configureTimeout = Duration(seconds: 5);

  AudioSession? _session;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _noisySub;
  bool _attached = false;
  bool _disposed = false;
  bool _desiredActive = false;
  void Function(bool begin, AudioFocusInterruptionType type)? _onInterruption;
  void Function()? _onBecomingNoisy;

  @override
  Future<void> attach({
    required void Function(bool begin, AudioFocusInterruptionType type)
        onInterruption,
    required void Function() onBecomingNoisy,
  }) async {
    _onInterruption = onInterruption;
    _onBecomingNoisy = onBecomingNoisy;
    if (_attached || _disposed) return;
    // 其它桌面平台没有音频焦点/耳机拔出事件，直接降级为 no-op。
    if (!Platform.isAndroid && !Platform.isIOS) return;
    _attached = true;
    try {
      final session = await AudioSession.instance.timeout(_configureTimeout);
      if (_disposed) return;
      _session = session;
      await session
          .configure(const AudioSessionConfiguration.music())
          .timeout(_configureTimeout);
      _interruptionSub = session.interruptionEventStream.listen(
        (event) {
          if (_disposed) return;
          final type = switch (event.type) {
            AudioInterruptionType.pause => AudioFocusInterruptionType.pause,
            AudioInterruptionType.duck => AudioFocusInterruptionType.duck,
            AudioInterruptionType.unknown => AudioFocusInterruptionType.unknown,
          };
          _onInterruption?.call(event.begin, type);
        },
        onError: (Object _) {},
      );
      _noisySub = session.becomingNoisyEventStream.listen(
        (_) {
          if (!_disposed) _onBecomingNoisy?.call();
        },
        onError: (Object _) {},
      );
      // 初始化完成前若已经开始播放，补一次音频焦点申请。
      if (_desiredActive && !_disposed) {
        try {
          await session.setActive(true).timeout(_configureTimeout);
        } catch (_) {}
      }
    } catch (_) {
      // 平台不支持 audio_session 时静默降级，不影响播放。
    }
  }

  @override
  Future<void> setActive(bool active) async {
    if (_disposed) return;
    _desiredActive = active;
    final session = _session;
    if (session == null) return;
    try {
      await session.setActive(active).timeout(_configureTimeout);
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final interruptionSub = _interruptionSub;
    final noisySub = _noisySub;
    _interruptionSub = null;
    _noisySub = null;
    try {
      await interruptionSub?.cancel();
    } catch (_) {}
    try {
      await noisySub?.cancel();
    } catch (_) {}
    final session = _session;
    _session = null;
    if (session != null) {
      try {
        await session.setActive(false).timeout(_configureTimeout);
      } catch (_) {}
    }
  }
}
