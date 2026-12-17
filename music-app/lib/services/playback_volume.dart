/// 播放器音量状态：0-100 整数百分比，支持 1% 步进调节、静音/恢复与持久化。
///
/// 仅维护应用内播放器音量，不修改系统媒体音量。
class PlaybackVolume {
  PlaybackVolume({
    int initialPercent = 100,
    int lastAudiblePercent = 100,
  })  : _percent = initialPercent.clamp(0, 100),
        _lastAudible = lastAudiblePercent.clamp(1, 100) {
    if (_percent > 0) {
      _lastAudible = _percent;
    }
  }

  int _percent;
  int _lastAudible;

  /// 当前音量百分比（0-100，步进 1）。
  int get percent => _percent;

  /// 0.0-1.0 的播放器增益，直接传给底层播放器。
  double get gain => _percent / 100.0;

  bool get muted => _percent == 0;

  /// 静音前或最近一次非零音量，用于取消静音时恢复。
  int get lastAudiblePercent => _lastAudible;

  /// 设置音量百分比（自动收敛到 0-100）；值变化时返回 true。
  bool setPercent(int percent) {
    final next = percent.clamp(0, 100);
    if (next == _percent) return false;
    _percent = next;
    if (next > 0) _lastAudible = next;
    return true;
  }

  /// 在静音与上一次非零音量之间切换，返回切换后的百分比。
  int toggleMute() {
    setPercent(_percent > 0 ? 0 : _lastAudible);
    return _percent;
  }
}
