import 'dart:async';

/// 播放器音量渐入渐出控制器（仅调整播放器自身音量，不修改系统音量）。
class PlaybackFader {
  PlaybackFader({
    required this.applyVolume,
    this.fadeInDuration = const Duration(milliseconds: 300),
    this.fadeOutDuration = const Duration(milliseconds: 250),
    this.tick = const Duration(milliseconds: 20),
  });

  final Future<void> Function(double volume) applyVolume;
  final Duration fadeInDuration;
  final Duration fadeOutDuration;
  final Duration tick;

  double _volume = 1.0;
  int _token = 0;
  Timer? _timer;
  Completer<bool>? _pending;

  double get volume => _volume;

  /// 直接重置内部音量值（不调用底层播放器），用于起播前准备。
  void reset(double value) {
    _cancel();
    _volume = value.clamp(0.0, 1.0);
  }

  /// 立即设置音量（静音切换等），取消当前渐变。
  void setImmediate(double value) {
    _cancel();
    _volume = value.clamp(0.0, 1.0);
    unawaited(_safeApply(_volume));
  }

  Future<bool> fadeIn({double target = 1.0}) {
    return _run(target.clamp(0.0, 1.0), fadeInDuration);
  }

  Future<bool> fadeOut() {
    return _run(0.0, fadeOutDuration);
  }

  /// 取消正在进行的渐变；被取消的 fade 返回 false。
  void cancel() {
    _cancel();
  }

  void _cancel() {
    _token += 1;
    _timer?.cancel();
    _timer = null;
    final pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) {
      pending.complete(false);
    }
  }

  Future<bool> _run(double target, Duration duration) {
    _cancel();
    final token = _token;
    final pending = Completer<bool>();
    _pending = pending;
    final start = _volume;
    if (duration <= Duration.zero || (start - target).abs() < 0.001) {
      _volume = target;
      unawaited(_safeApply(target));
      _pending = null;
      pending.complete(true);
      return pending.future;
    }
    var elapsedMs = 0;
    final stepMs = tick.inMilliseconds > 0 ? tick.inMilliseconds : 1;
    _timer = Timer.periodic(tick, (timer) {
      if (token != _token) {
        timer.cancel();
        return;
      }
      elapsedMs += stepMs;
      final totalMs = duration.inMilliseconds;
      final t = totalMs <= 0 ? 1.0 : (elapsedMs / totalMs).clamp(0.0, 1.0);
      // smoothstep 缓动，听感更自然
      final eased = t * t * (3 - 2 * t);
      final value = (start + (target - start) * eased).clamp(0.0, 1.0);
      _volume = value;
      unawaited(_safeApply(value));
      if (t >= 1.0) {
        timer.cancel();
        _timer = null;
        _volume = target;
        if (identical(_pending, pending)) _pending = null;
        if (!pending.isCompleted) pending.complete(true);
      }
    });
    return pending.future;
  }

  Future<void> _safeApply(double value) async {
    try {
      await applyVolume(value);
    } catch (_) {
      // 播放器已释放或通道暂不可用时忽略音量设置失败
    }
  }
}
