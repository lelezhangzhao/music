import 'dart:convert';

import 'package:flutter/services.dart' show AssetBundle, rootBundle;

/// 随安装包内置的版本更新说明（assets/release_notes.json）。
class AppReleaseNotes {
  const AppReleaseNotes._();

  static const assetPath = 'assets/release_notes.json';

  static Future<Map<int, String>> loadBundled({AssetBundle? bundle}) async {
    try {
      final raw = await (bundle ?? rootBundle).loadString(assetPath);
      return parse(raw);
    } catch (_) {
      return const <int, String>{};
    }
  }

  static Map<int, String> parse(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const <int, String>{};
    final result = <int, String>{};
    decoded.forEach((key, value) {
      final code = int.tryParse(key.toString());
      if (code == null || code <= 0 || value is! String) return;
      final text = value.trim();
      if (text.isEmpty) return;
      result[code] = text;
    });
    return result;
  }

  /// 汇总 (fromExclusive, toInclusive] 区间内的更新说明；跨多个版本时带版本号分节。
  static String notesBetween(
    Map<int, String> notes, {
    required int fromExclusive,
    required int toInclusive,
  }) {
    final codes = notes.keys
        .where((code) =>
            code > fromExclusive &&
            code <= toInclusive &&
            (notes[code] ?? '').trim().isNotEmpty)
        .toList()
      ..sort();
    if (codes.isEmpty) return '';
    if (codes.length == 1) return notes[codes.first]!.trim();
    return codes.map((code) => 'v$code\n${notes[code]!.trim()}').join('\n\n');
  }
}
