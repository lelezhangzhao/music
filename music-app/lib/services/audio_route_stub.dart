import 'audio_route_base.dart';

AudioRouteMonitor createAudioRouteMonitor() => _StubAudioRouteMonitor();

class _StubAudioRouteMonitor implements AudioRouteMonitor {
  @override
  Future<AudioRouteSnapshot> start() async =>
      const AudioRouteSnapshot(bluetooth: false);

  @override
  Future<AudioRouteSnapshot> getState() async =>
      const AudioRouteSnapshot(bluetooth: false);

  @override
  Future<void> stop() async {}

  @override
  void setListener(void Function(AudioRouteSnapshot snapshot)? listener) {}
}
