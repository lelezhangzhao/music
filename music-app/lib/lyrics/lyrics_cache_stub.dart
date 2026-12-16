import 'lyrics_cache_base.dart';

LyricsCacheStore createLyricsCacheStore() => MemoryLyricsCacheStore();

/// 无本地文件系统的平台（Web）使用内存缓存，仅在本次运行内有效。
class MemoryLyricsCacheStore implements LyricsCacheStore {
  final Map<String, Map<String, dynamic>> _data = <String, Map<String, dynamic>>{};

  @override
  Future<Map<String, dynamic>?> read(String trackId) async {
    final value = _data[trackId];
    return value == null ? null : Map<String, dynamic>.from(value);
  }

  @override
  Future<void> write(String trackId, Map<String, dynamic> data) async {
    _data[trackId] = Map<String, dynamic>.from(data);
  }

  @override
  Future<void> delete(String trackId) async {
    _data.remove(trackId);
  }
}
