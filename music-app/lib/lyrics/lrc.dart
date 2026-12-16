/// LRC 歌词解析与文档模型（纯 Dart，无平台依赖）。
library;

import 'dart:convert';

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

final RegExp _timeTag = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
final RegExp _offsetTag = RegExp(r'\[offset:\s*([+-]?\d+)\s*\]', caseSensitive: false);
final RegExp _metaTag = RegExp(r'^\[([a-zA-Z#]+):(.*)\]\s*$');
final RegExp _enhancedTag = RegExp(r'<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>');

int _parseFraction(String? fraction) {
  if (fraction == null || fraction.isEmpty) return 0;
  if (fraction.length == 1) return int.parse(fraction) * 100;
  if (fraction.length == 2) return int.parse(fraction) * 10;
  return int.parse(fraction.substring(0, 3));
}

/// 解析带时间轴的 LRC 文本。
///
/// - 支持一行多个时间标签（`[00:12.00][01:20.00]歌词`）
/// - 支持 `[offset:±ms]` 全局偏移（正值让歌词提前出现）
/// - 忽略 `[ti:]` / `[ar:]` 等元数据标签，剥离增强 LRC 的逐字标签 `<mm:ss.xx>`
/// - 结果按时间升序排列；空文本行会被丢弃
LyricsDocument parseSyncedLrc(String raw) {
  var offsetMs = 0;
  final offsetMatch = _offsetTag.firstMatch(raw);
  if (offsetMatch != null) {
    offsetMs = int.tryParse(offsetMatch.group(1) ?? '') ?? 0;
  }

  final entries = <_TimedEntry>[];
  var order = 0;
  for (final rawLine in const LineSplitter().convert(raw)) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final matches = _timeTag.allMatches(line).toList();
    if (matches.isEmpty) continue;
    if (matches.length == 1 && _metaTag.hasMatch(line)) continue;

    var text = line.replaceAll(_timeTag, '');
    text = text.replaceAll(_enhancedTag, '').trim();
    if (text.isEmpty) continue;

    for (final match in matches) {
      final minutes = int.tryParse(match.group(1) ?? '') ?? 0;
      final seconds = int.tryParse(match.group(2) ?? '') ?? 0;
      final fractionMs = _parseFraction(match.group(3));
      var ms = minutes * 60000 + seconds * 1000 + fractionMs - offsetMs;
      if (ms < 0) ms = 0;
      entries.add(_TimedEntry(ms, order++, text));
    }
  }
  entries.sort((a, b) {
    final byTime = a.timeMs.compareTo(b.timeMs);
    if (byTime != 0) return byTime;
    return a.order.compareTo(b.order);
  });
  return LyricsDocument(
    lines: entries
        .map((e) => LyricLine(time: Duration(milliseconds: e.timeMs), text: e.text))
        .toList(),
    synced: true,
  );
}

/// 解析纯文本歌词（无时间轴）。
LyricsDocument parsePlainLyrics(String raw) {
  final lines = const LineSplitter()
      .convert(raw)
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .map((l) => LyricLine(time: Duration.zero, text: l))
      .toList();
  return LyricsDocument(lines: lines, synced: false);
}

class _TimedEntry {
  const _TimedEntry(this.timeMs, this.order, this.text);

  final int timeMs;
  final int order;
  final String text;
}
