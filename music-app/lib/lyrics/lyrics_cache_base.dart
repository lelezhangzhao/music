/// 歌词本地缓存存储接口。
abstract class LyricsCacheStore {
  /// 读取某首歌缓存的歌词记录，不存在或损坏时返回 null。
  Future<Map<String, dynamic>?> read(String trackId);

  /// 写入某首歌的歌词记录（应尽量原子写入）。
  Future<void> write(String trackId, Map<String, dynamic> data);
}
