import 'audio_focus_base.dart';

AudioFocusCoordinator createAudioFocusCoordinator() =>
    _NoopAudioFocusCoordinator();

class _NoopAudioFocusCoordinator implements AudioFocusCoordinator {
  @override
  Future<void> attach({
    required void Function(bool begin, AudioFocusInterruptionType type)
        onInterruption,
    required void Function() onBecomingNoisy,
  }) async {}

  @override
  Future<void> setActive(bool active) async {}

  @override
  Future<void> dispose() async {}
}
