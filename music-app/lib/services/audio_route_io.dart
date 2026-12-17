import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'audio_route_base.dart';

AudioRouteMonitor createAudioRouteMonitor() {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    return _AndroidAudioRouteMonitor();
  }
  return _FallbackAudioRouteMonitor();
}

class _FallbackAudioRouteMonitor implements AudioRouteMonitor {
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

class _AndroidAudioRouteMonitor implements AudioRouteMonitor {
  static const MethodChannel _channel =
      MethodChannel('com.localmusic.music_app/audio_route');

  void Function(AudioRouteSnapshot snapshot)? _listener;
  bool _handlerInstalled = false;

  void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onRouteChanged' && call.arguments is Map) {
        final snapshot =
            audioRouteSnapshotFromMap(call.arguments as Map<Object?, Object?>);
        _listener?.call(snapshot);
      }
      return null;
    });
  }

  @override
  Future<AudioRouteSnapshot> start() async {
    _ensureHandler();
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('start');
      if (raw != null) return audioRouteSnapshotFromMap(raw);
    } catch (_) {}
    return const AudioRouteSnapshot(bluetooth: false);
  }

  @override
  Future<AudioRouteSnapshot> getState() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('getState');
      if (raw != null) return audioRouteSnapshotFromMap(raw);
    } catch (_) {}
    return const AudioRouteSnapshot(bluetooth: false);
  }

  @override
  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }

  @override
  void setListener(void Function(AudioRouteSnapshot snapshot)? listener) {
    _listener = listener;
  }
}
