/// 音频输出路由快照（蓝牙耳机 / 当前是否有音乐在播放）。
class AudioRouteSnapshot {
  const AudioRouteSnapshot({
    required this.bluetooth,
    this.musicActive = false,
    this.types = const <int>[],
  });

  final bool bluetooth;
  final bool musicActive;
  final List<int> types;

  @override
  String toString() =>
      'AudioRouteSnapshot(bluetooth: $bluetooth, musicActive: $musicActive, types: $types)';
}

/// 音频路由监听器接口；Android 端由原生 AudioManager 设备回调驱动，其它平台为空实现。
abstract class AudioRouteMonitor {
  Future<AudioRouteSnapshot> start();
  Future<AudioRouteSnapshot> getState();
  Future<void> stop();
  void setListener(void Function(AudioRouteSnapshot snapshot)? listener);
}

AudioRouteSnapshot audioRouteSnapshotFromMap(Map<Object?, Object?> raw) {
  final typesRaw = raw['types'];
  final types = <int>[];
  if (typesRaw is List) {
    for (final item in typesRaw) {
      if (item is num) types.add(item.toInt());
    }
  }
  return AudioRouteSnapshot(
    bluetooth: raw['bluetooth'] == true,
    musicActive: raw['musicActive'] == true,
    types: types,
  );
}
