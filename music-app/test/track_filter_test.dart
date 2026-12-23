import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/models.dart';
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

  test('轻音乐语种可能多选、可序列化并作为 lang 参数下发', () {
    final filter = TrackFilter(langs: {'华语', kLightMusicLang});

    expect(filter.toQuery()['lang'], containsAll(<String>['华语', '轻音乐']));
    expect(
      TrackFilter.fromJson(filter.toJson()).langs,
      {'华语', kLightMusicLang},
    );
  });

  test('语种分面按固定顺序展示，未知值保持后端顺序附后', () {
    final items = <FacetItem>[
      const FacetItem(value: '华语', count: 100),
      const FacetItem(value: '英语', count: 80),
      const FacetItem(value: '纯音乐', count: 50),
      const FacetItem(value: '日语', count: 30),
      const FacetItem(value: '轻音乐', count: 20),
      const FacetItem(value: '闽南语', count: 5),
    ];

    expect(
      orderLangFacets(items).map((e) => e.value).toList(),
      ['华语', '英语', '日语', '轻音乐', '纯音乐', '闽南语'],
    );
  });

  test('旧曲库分面没有轻音乐时补计数 0 的占位项，曲库有时保留真实计数', () {
    final legacy = langFacetsForPanel(const [
      FacetItem(value: '华语', count: 100),
      FacetItem(value: '英语', count: 80),
    ]);
    expect(legacy.map((e) => e.value).toList(), ['华语', '英语', '轻音乐']);
    final light = legacy.firstWhere((e) => e.value == kLightMusicLang);
    expect(light.count, 0);
    expect(isLangFacetAvailable(light), isFalse);
    expect(isLangFacetAvailable(legacy.first), isTrue);

    final fresh = langFacetsForPanel(const [
      FacetItem(value: '华语', count: 100),
      FacetItem(value: '轻音乐', count: 42),
    ]);
    expect(fresh.map((e) => e.value).toList(), ['华语', '轻音乐']);
    expect(fresh.last.count, 42);
    expect(isLangFacetAvailable(fresh.last), isTrue);
  });
}
