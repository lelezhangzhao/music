/// 歌词文档模型（纯 Dart，无平台依赖）。
///
/// LRC / 纯文本的解析统一由本地代理（music-agent）完成，App 只消费结构化歌词行。
library;

/// 一行歌词及其时间点。
class LyricLine {
  const LyricLine({required this.time, required this.text});

  final Duration time;
  final String text;
}

/// 解析后的歌词文档。
class LyricsDocument {
  const LyricsDocument({required this.lines, required this.synced});

  final List<LyricLine> lines;

  /// 是否带时间轴；false 表示纯文本歌词（没有逐句高亮与跳转）。
  final bool synced;

  bool get isEmpty => lines.isEmpty;

  /// 返回 [position] 所在的歌词行下标；在第一句之前或非同步歌词时返回 -1。
  int indexAt(Duration position) {
    if (!synced || lines.isEmpty) return -1;
    final ms = position.inMilliseconds;
    var lo = 0;
    var hi = lines.length - 1;
    var answer = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (lines[mid].time.inMilliseconds <= ms) {
        answer = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return answer;
  }

  LyricLine? lineAt(Duration position) {
    final index = indexAt(position);
    if (index < 0) return null;
    return lines[index];
  }
}
