import 'dart:async';

import 'audio_route_base.dart';
import 'audio_route.dart';

/// 播放器需要暴露给蓝牙自动控制的动作；PlayerController 实现此接口。
abstract class BluetoothPlaybackTarget {
  bool get canAutoResume;
  bool get isPlaying;
  Future<void> resumeWithFade();
  Future<void> pauseWithFade();
}

/// 蓝牙耳机联动：
/// - 蓝牙从“未连接”变为“已连接”时，若本 App 处于暂停且未有其它音乐在播放，
///   自动继续播放（渐入）；
/// - 蓝牙断开时，若本 App 正在播放，自动暂停（渐出）。
///
/// 启动/监听开始时只记录基线状态，不因已连接的蓝牙而触发自动播放。
class BluetoothPlaybackCoordinator {
  BluetoothPlaybackCoordinator({
    required AudioRouteMonitor monitor,
    required BluetoothPlaybackTarget target,
    required bool Function() isEnabled,
  })  : _monitor = monitor,
        _target = target,
        _isEnabled = isEnabled;

  final AudioRouteMonitor _monitor;
  final BluetoothPlaybackTarget _target;
  final bool Function() _isEnabled;

  AudioRouteSnapshot? _last;
  bool _started = false;
  bool _disposed = false;

  AudioRouteSnapshot? get lastSnapshot => _last;

  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    _monitor.setListener(_onRouteChanged);
    try {
      final snapshot = await _monitor.start();
      if (_disposed) return;
      _last = snapshot;
    } catch (_) {
      // 平台通道不可用时保持静默，不影响播放
    }
  }

  void _onRouteChanged(AudioRouteSnapshot snapshot) {
    if (_disposed) return;
    final previous = _last;
    _last = snapshot;
    // 没有基线时只记录，不触发动作
    if (previous == null) return;
    if (!_isEnabled()) return;
    final connected = !previous.bluetooth && snapshot.bluetooth;
    final disconnected = previous.bluetooth && !snapshot.bluetooth;
    if (connected) {
      // 若其它播放器正在放音乐（如 Poweramp），不抢播放
      if (snapshot.musicActive) return;
      if (_target.canAutoResume) {
        unawaited(_target.resumeWithFade());
      }
    } else if (disconnected) {
      if (_target.isPlaying) {
        unawaited(_target.pauseWithFade());
      }
    }
  }

  Future<void> stop() async {
    if (_disposed) return;
    _disposed = true;
    _monitor.setListener(null);
    try {
      await _monitor.stop();
    } catch (_) {}
    _last = null;
  }

  void dispose() {
    unawaited(stop());
  }
}
