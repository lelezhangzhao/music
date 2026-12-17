import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/services/audio_route.dart';
import 'package:music_app/services/audio_route_base.dart';
import 'package:music_app/services/bluetooth_autoplay.dart';

class _FakeMonitor implements AudioRouteMonitor {
  _FakeMonitor(this.initial);

  AudioRouteSnapshot initial;
  void Function(AudioRouteSnapshot snapshot)? listener;
  bool started = false;
  bool stopped = false;

  @override
  Future<AudioRouteSnapshot> start() async {
    started = true;
    return initial;
  }

  @override
  Future<AudioRouteSnapshot> getState() async => initial;

  @override
  Future<void> stop() async {
    stopped = true;
  }

  @override
  void setListener(void Function(AudioRouteSnapshot snapshot)? listener) {
    this.listener = listener;
  }

  void push(AudioRouteSnapshot snapshot) {
    listener?.call(snapshot);
  }
}

class _FakeTarget implements BluetoothPlaybackTarget {
  bool canResume = true;
  bool playing = false;
  int resumes = 0;
  int pauses = 0;

  @override
  bool get canAutoResume => canResume;

  @override
  bool get isPlaying => playing;

  @override
  Future<void> resumeWithFade() async {
    resumes++;
    playing = true;
  }

  @override
  Future<void> pauseWithFade() async {
    pauses++;
    playing = false;
  }
}

AudioRouteSnapshot _snap({bool bt = false, bool music = false}) =>
    AudioRouteSnapshot(bluetooth: bt, musicActive: music);

void main() {
  test('start 只记录基线，不因已连接蓝牙触发自动播放', () async {
    final monitor = _FakeMonitor(_snap(bt: true));
    final target = _FakeTarget();
    final coordinator = BluetoothPlaybackCoordinator(
      monitor: monitor,
      target: target,
      isEnabled: () => true,
    );
    await coordinator.start();
    expect(monitor.started, isTrue);
    expect(coordinator.lastSnapshot?.bluetooth, isTrue);
    expect(target.resumes, 0);
    coordinator.dispose();
  });

  test('暂停时连上蓝牙耳机自动续播（渐入）', () async {
    final monitor = _FakeMonitor(_snap(bt: false));
    final target = _FakeTarget();
    final coordinator = BluetoothPlaybackCoordinator(
      monitor: monitor,
      target: target,
      isEnabled: () => true,
    );
    await coordinator.start();
    monitor.push(_snap(bt: true));
    await Future<void>.delayed(Duration.zero);
    expect(target.resumes, 1);
    expect(target.playing, isTrue);

    // 已在播放时再次收到连接事件不重复触发
    monitor.push(_snap(bt: true));
    await Future<void>.delayed(Duration.zero);
    expect(target.resumes, 1);
    coordinator.dispose();
  });

  test('其它播放器正在放歌时不抢播', () async {
    final monitor = _FakeMonitor(_snap(bt: false));
    final target = _FakeTarget();
    final coordinator = BluetoothPlaybackCoordinator(
      monitor: monitor,
      target: target,
      isEnabled: () => true,
    );
    await coordinator.start();
    monitor.push(_snap(bt: true, music: true));
    await Future<void>.delayed(Duration.zero);
    expect(target.resumes, 0);
    coordinator.dispose();
  });

  test('断开蓝牙耳机时正在播放则自动暂停（渐出）', () async {
    final monitor = _FakeMonitor(_snap(bt: true));
    final target = _FakeTarget()..playing = true;
    final coordinator = BluetoothPlaybackCoordinator(
      monitor: monitor,
      target: target,
      isEnabled: () => true,
    );
    await coordinator.start();
    monitor.push(_snap(bt: false));
    await Future<void>.delayed(Duration.zero);
    expect(target.pauses, 1);
    expect(target.playing, isFalse);

    // 未在播放时不调用暂停
    monitor.push(_snap(bt: true));
    await Future<void>.delayed(Duration.zero);
    expect(target.resumes, 1);
    monitor.push(_snap(bt: false));
    await Future<void>.delayed(Duration.zero);
    expect(target.pauses, 2);
    coordinator.dispose();
  });

  test('未播放时断开蓝牙不触发暂停', () async {
    final monitor = _FakeMonitor(_snap(bt: true));
    final target = _FakeTarget()..playing = false;
    final coordinator = BluetoothPlaybackCoordinator(
      monitor: monitor,
      target: target,
      isEnabled: () => true,
    );
    await coordinator.start();
    monitor.push(_snap(bt: false));
    await Future<void>.delayed(Duration.zero);
    expect(target.pauses, 0);
    coordinator.dispose();
  });

  test('关闭开关后不响应蓝牙事件', () async {
    var enabled = false;
    final monitor = _FakeMonitor(_snap(bt: false));
    final target = _FakeTarget();
    final coordinator = BluetoothPlaybackCoordinator(
      monitor: monitor,
      target: target,
      isEnabled: () => enabled,
    );
    await coordinator.start();
    monitor.push(_snap(bt: true));
    await Future<void>.delayed(Duration.zero);
    expect(target.resumes, 0);

    enabled = true;
    monitor.push(_snap(bt: false));
    monitor.push(_snap(bt: true));
    await Future<void>.delayed(Duration.zero);
    expect(target.resumes, 1);
    coordinator.dispose();
  });

  test('stop 注销监听并停止原生监听', () async {
    final monitor = _FakeMonitor(_snap());
    final target = _FakeTarget();
    final coordinator = BluetoothPlaybackCoordinator(
      monitor: monitor,
      target: target,
      isEnabled: () => true,
    );
    await coordinator.start();
    await coordinator.stop();
    expect(monitor.stopped, isTrue);
    expect(monitor.listener, isNull);
    monitor.listener?.call(_snap(bt: true));
    expect(target.resumes, 0);
  });
}
