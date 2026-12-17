import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/services/playback_fader.dart';

void main() {
  test('fadeIn 在时长内从 0 平滑升到目标音量', () {
    fakeAsync((async) {
      final applied = <double>[];
      final fader = PlaybackFader(
        applyVolume: (v) async {
          applied.add(v);
        },
      );
      fader.reset(0);
      bool? result;
      fader.fadeIn(target: 1.0).then((v) => result = v);
      async.elapse(const Duration(milliseconds: 100));
      expect(applied, isNotEmpty);
      expect(fader.volume, greaterThan(0));
      expect(fader.volume, lessThan(1));
      async.elapse(const Duration(milliseconds: 300));
      expect(result, isTrue);
      expect(fader.volume, 1.0);
      expect(applied.last, 1.0);
      for (var i = 1; i < applied.length; i++) {
        expect(applied[i], greaterThanOrEqualTo(applied[i - 1]));
      }
    });
  });

  test('fadeOut 降到 0 并报告完成', () {
    fakeAsync((async) {
      final applied = <double>[];
      final fader = PlaybackFader(
        applyVolume: (v) async {
          applied.add(v);
        },
      );
      fader.reset(1.0);
      bool? result;
      fader.fadeOut().then((v) => result = v);
      async.elapse(const Duration(milliseconds: 300));
      expect(result, isTrue);
      expect(fader.volume, 0.0);
      expect(applied.last, 0.0);
    });
  });

  test('cancel 中断渐变并返回 false', () {
    fakeAsync((async) {
      final applied = <double>[];
      final fader = PlaybackFader(
        applyVolume: (v) async {
          applied.add(v);
        },
      );
      fader.reset(0);
      bool? result;
      fader.fadeIn().then((v) => result = v);
      async.elapse(const Duration(milliseconds: 60));
      final countAtCancel = applied.length;
      fader.cancel();
      async.flushMicrotasks();
      expect(result, isFalse);
      final volumeAtCancel = fader.volume;
      async.elapse(const Duration(milliseconds: 500));
      expect(fader.volume, volumeAtCancel);
      expect(applied.length, countAtCancel);
    });
  });

  test('setImmediate 立即生效并取消正在进行的渐变', () {
    fakeAsync((async) {
      final applied = <double>[];
      final fader = PlaybackFader(
        applyVolume: (v) async {
          applied.add(v);
        },
      );
      fader.reset(0);
      bool? result;
      fader.fadeIn().then((v) => result = v);
      async.elapse(const Duration(milliseconds: 40));
      fader.setImmediate(0.35);
      async.flushMicrotasks();
      expect(result, isFalse);
      expect(fader.volume, 0.35);
      expect(applied.last, 0.35);
      async.elapse(const Duration(milliseconds: 400));
      expect(fader.volume, 0.35);
    });
  });

  test('applyVolume 抛异常时不中断渐变', () {
    fakeAsync((async) {
      final fader = PlaybackFader(
        applyVolume: (v) async {
          throw StateError('channel closed');
        },
      );
      fader.reset(0);
      bool? result;
      fader.fadeIn().then((v) => result = v);
      async.elapse(const Duration(milliseconds: 400));
      expect(result, isTrue);
      expect(fader.volume, 1.0);
    });
  });
}
