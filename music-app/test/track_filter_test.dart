import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/track_filter.dart';

void main() {
  test('TrackFilter 序列化保留搜索关键词 query', () {
    final filter = TrackFilter(
      query: '轻音乐',
      artists: {'周杰伦'},
      tags: {'轻音乐'},
      sort: 'recent',
      favoritesOnly: true,
    );

    final restored = TrackFilter.fromJson(filter.toJson());

    expect(restored.query, '轻音乐');
    expect(restored.artists, {'周杰伦'});
    expect(restored.tags, {'轻音乐'});
    expect(restored.sort, 'recent');
    expect(restored.favoritesOnly, isTrue);
    expect(restored.toQuery()['q'], '轻音乐');
  });

  test('默认筛选选中语种「华语」且可序列化恢复', () {
    final filter = TrackFilter.defaults();

    expect(filter.langs, {'华语'});
    expect(filter.toQuery()['lang'], ['华语']);
    expect(filter.hasAnyCondition, isTrue);

    final restored = TrackFilter.fromJson(filter.toJson());
    expect(restored.langs, {'华语'});
  });

  test('旧版筛选记忆缺少 query 字段时回退为空字符串', () {
    final restored = TrackFilter.fromJson(<String, dynamic>{
      'sort': 'title',
      'favorites_only': false,
    });

    expect(restored.query, isEmpty);
    expect(restored.sort, 'title');
  });
}
