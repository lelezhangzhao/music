import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'lyrics_cache_base.dart';

LyricsCacheStore createLyricsCacheStore() => IoLyricsCacheStore();

/// 把歌词缓存为 `<应用支持目录>/lyrics/<trackId>.json`，跨会话复用。
class IoLyricsCacheStore implements LyricsCacheStore {
  IoLyricsCacheStore({Directory? directory}) : _injectedDirectory = directory;

  final Directory? _injectedDirectory;
  Directory? _directory;

  Future<Directory> _ensureDirectory() async {
    final existing = _directory;
    if (existing != null) return existing;
    final base = _injectedDirectory ?? await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/lyrics');
    await dir.create(recursive: true);
    _directory = dir;
    return dir;
  }

  String _safeId(String id) => id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

  @override
  Future<Map<String, dynamic>?> read(String trackId) async {
    try {
      final dir = await _ensureDirectory();
      final file = File('${dir.path}/${_safeId(trackId)}.json');
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map) return decoded.cast<String, dynamic>();
      return null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String trackId, Map<String, dynamic> data) async {
    try {
      final dir = await _ensureDirectory();
      final target = File('${dir.path}/${_safeId(trackId)}.json');
      final tmp = File('${target.path}.tmp');
      await tmp.writeAsString(jsonEncode(data), flush: true);
      await tmp.rename(target.path);
    } catch (_) {
      // 本地缓存写入失败不影响在线歌词展示
    }
  }

  @override
  Future<void> delete(String trackId) async {
    try {
      final dir = await _ensureDirectory();
      final file = File('${dir.path}/${_safeId(trackId)}.json');
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 删除缓存失败时忽略
    }
  }
}
