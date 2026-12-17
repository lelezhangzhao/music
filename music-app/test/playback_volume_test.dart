import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/services/playback_volume.dart';

void main() {
  test('默认音量 100%，可按 1% 步进调节', () {
    final volume = PlaybackVolume();
    expect(volume.percent, 100);
    expect(volume.gain, 1.0);
    expect(volume.muted, isFalse);

    expect(volume.setPercent(73), isTrue);
    expect(volume.percent, 73);
    expect(volume.gain, closeTo(0.73, 1e-9));
    // 相同值不触发变更
    expect(volume.setPercent(73), isFalse);

    expect(volume.setPercent(74), isTrue);
    expect(volume.gain, closeTo(0.74, 1e-9));
    expect(volume.setPercent(75), isTrue);
    expect(volume.percent, 75);
    // 相邻 1% 之间的增益差固定为 0.01
    expect(volume.gain - 0.74, closeTo(0.01, 1e-9));
  });

  test('音量百分比收敛到 0-100', () {
    final volume = PlaybackVolume();
    volume.setPercent(150);
    expect(volume.percent, 100);
    volume.setPercent(-5);
    expect(volume.percent, 0);
    expect(volume.gain, 0.0);
    expect(volume.muted, isTrue);
  });

  test('静音切换后恢复到静音前的音量', () {
    final volume = PlaybackVolume();
    volume.setPercent(35);
    expect(volume.toggleMute(), 0);
    expect(volume.muted, isTrue);
    expect(volume.gain, 0.0);
    expect(volume.toggleMute(), 35);
    expect(volume.muted, isFalse);
    expect(volume.gain, closeTo(0.35, 1e-9));
  });

  test('调到 0% 后再切换静音恢复最近一次非零音量', () {
    final volume = PlaybackVolume();
    volume.setPercent(12);
    volume.setPercent(0);
    expect(volume.lastAudiblePercent, 12);
    expect(volume.toggleMute(), 12);
    expect(volume.percent, 12);
  });

  test('从持久化值恢复静音态与上次非零音量', () {
    final muted = PlaybackVolume(initialPercent: 0, lastAudiblePercent: 40);
    expect(muted.muted, isTrue);
    expect(muted.lastAudiblePercent, 40);
    expect(muted.toggleMute(), 40);

    final restored = PlaybackVolume(initialPercent: 66);
    expect(restored.percent, 66);
    expect(restored.lastAudiblePercent, 66);
  });
}
