import 'models.dart';

class SortOption {
  const SortOption(this.value, this.label);

  final String value;
  final String label;
}

const List<SortOption> kSortOptions = [
  SortOption('default', '默认排序'),
  SortOption('title', '按歌名'),
  SortOption('artist', '按歌手'),
  SortOption('recent', '最近添加'),
  SortOption('size', '文件大小'),
  SortOption('format', '按格式'),
];

String sortLabel(String value) {
  for (final option in kSortOptions) {
    if (option.value == value) return option.label;
  }
  return kSortOptions.first.label;
}

class FilterChipEntry {
  const FilterChipEntry({
    required this.dimension,
    required this.dimensionLabel,
    required this.value,
    required this.label,
    this.displayLabel,
  });

  final String dimension;
  final String dimensionLabel;
  final String value;
  final String label;
  final String? displayLabel;

  String get text => dimension == 'favorite' || dimension == 'query'
      ? (displayLabel ?? label)
      : '$label: ${displayLabel ?? value}';
}

/// 默认筛选语种：中文歌在曲库中归入「华语」。
const Set<String> kDefaultFilterLangs = <String>{'华语'};

/// 「轻音乐」语种标签：服务端把带「轻音乐」派生标签的纯音乐曲目折算成该语种分面值。
const String kLightMusicLang = '轻音乐';

/// 语种分面在筛选面板的展示顺序：语言在前，轻音乐/纯音乐等乐器类标记随后，
/// 「未知」置末；未列出的值保持后端返回顺序（按数量降序）附在最后。
const List<String> kLangFacetOrder = <String>[
  '华语',
  '粤语',
  '英语',
  '日语',
  '韩语',
  kLightMusicLang,
  '纯音乐',
  '未知',
];

/// 语种分面固定展示的标签：旧曲库分面里没有该值时补一个计数为 0 的占位项
/// （面板置灰不可选并给出提示），保证新标签可见、曲库更新后自动可用。
const List<String> kOptionalLangFacets = <String>[kLightMusicLang];

/// 语种分面是否可选：计数为 0 的占位项表示当前曲库暂无该语种的数据。
bool isLangFacetAvailable(FacetItem item) => item.count > 0;

List<FacetItem> _langFacetsOrdered(
  List<FacetItem> items, {
  required bool fillOptional,
}) {
  final known = <String, FacetItem>{};
  final extras = <FacetItem>[];
  for (final item in items) {
    if (kLangFacetOrder.contains(item.value)) {
      known.putIfAbsent(item.value, () => item);
    } else {
      extras.add(item);
    }
  }
  final out = <FacetItem>[];
  for (final value in kLangFacetOrder) {
    final existing = known[value];
    if (existing != null) {
      out.add(existing);
    } else if (fillOptional && kOptionalLangFacets.contains(value)) {
      out.add(FacetItem(value: value, count: 0));
    }
  }
  out.addAll(extras);
  return out;
}

/// 按 [kLangFacetOrder] 重排语种分面（不补占位项）。
List<FacetItem> orderLangFacets(List<FacetItem> items) =>
    _langFacetsOrdered(items, fillOptional: false);

/// 筛选面板展示的语种分面：排序后为 [kOptionalLangFacets] 中缺失的值补
/// 计数为 0 的占位项（[isLangFacetAvailable] 为 false，面板置灰并提示）。
List<FacetItem> langFacetsForPanel(List<FacetItem> items) =>
    _langFacetsOrdered(items, fillOptional: true);

/// 曲库筛选条件：不同维度 AND，同维度多选 OR。
class TrackFilter {
  TrackFilter({
    this.query = '',
    Set<String>? artists,
    Set<String>? categories,
    Set<String>? langs,
    Set<String>? exts,
    Set<String>? tags,
    Set<String>? genres,
    Set<String>? albums,
    Set<int>? decades,
    this.sort = 'default',
    this.favoritesOnly = false,
  })  : artists = {...?artists},
        categories = {...?categories},
        langs = {...?langs},
        exts = {...?exts},
        tags = {...?tags},
        genres = {...?genres},
        albums = {...?albums},
        decades = {...?decades};

  /// 默认筛选：未保存筛选记忆时优先展示中文（华语）歌曲。
  factory TrackFilter.defaults() => TrackFilter(langs: kDefaultFilterLangs);

  String query;
  final Set<String> artists;
  final Set<String> categories;
  final Set<String> langs;
  final Set<String> exts;
  final Set<String> tags;
  final Set<String> genres;
  final Set<String> albums;
  final Set<int> decades;
  String sort;
  bool favoritesOnly;

  TrackFilter clone() => TrackFilter(
        query: query,
        artists: artists,
        categories: categories,
        langs: langs,
        exts: exts,
        tags: tags,
        genres: genres,
        albums: albums,
        decades: decades,
        sort: sort,
        favoritesOnly: favoritesOnly,
      );

  bool get hasDimensionFilters =>
      artists.isNotEmpty ||
      categories.isNotEmpty ||
      langs.isNotEmpty ||
      exts.isNotEmpty ||
      tags.isNotEmpty ||
      genres.isNotEmpty ||
      albums.isNotEmpty ||
      decades.isNotEmpty ||
      favoritesOnly;

  bool get hasAnyCondition =>
      hasDimensionFilters || query.trim().isNotEmpty;

  int get activeCount =>
      artists.length +
      categories.length +
      langs.length +
      exts.length +
      tags.length +
      genres.length +
      albums.length +
      decades.length +
      (favoritesOnly ? 1 : 0);

  void clearDimensions() {
    artists.clear();
    categories.clear();
    langs.clear();
    exts.clear();
    tags.clear();
    genres.clear();
    albums.clear();
    decades.clear();
    favoritesOnly = false;
  }

  void removeDimension(String dimension, String value) {
    switch (dimension) {
      case 'artist':
        artists.remove(value);
        break;
      case 'category':
        categories.remove(value);
        break;
      case 'lang':
        langs.remove(value);
        break;
      case 'ext':
        exts.remove(value.toLowerCase());
        break;
      case 'tag':
        tags.remove(value);
        break;
      case 'genre':
        genres.remove(value);
        break;
      case 'album':
        albums.remove(value);
        break;
      case 'decade':
        decades.remove(int.tryParse(value));
        break;
      case 'favorite':
        favoritesOnly = false;
        break;
    }
  }

  List<FilterChipEntry> activeChips() {
    final out = <FilterChipEntry>[];
    if (favoritesOnly) {
      out.add(const FilterChipEntry(
        dimension: 'favorite',
        dimensionLabel: '收藏',
        value: 'favorite',
        label: '我的收藏',
      ));
    }
    for (final v in categories) {
      out.add(FilterChipEntry(
        dimension: 'category',
        dimensionLabel: '分类',
        value: v,
        label: '分类',
      ));
    }
    for (final v in langs) {
      out.add(FilterChipEntry(
        dimension: 'lang',
        dimensionLabel: '语种',
        value: v,
        label: '语种',
      ));
    }
    for (final v in exts) {
      out.add(FilterChipEntry(
        dimension: 'ext',
        dimensionLabel: '格式',
        value: v,
        label: '格式',
        displayLabel: v.toUpperCase(),
      ));
    }
    for (final v in tags) {
      out.add(FilterChipEntry(
        dimension: 'tag',
        dimensionLabel: '标签',
        value: v,
        label: '标签',
      ));
    }
    for (final v in genres) {
      out.add(FilterChipEntry(
        dimension: 'genre',
        dimensionLabel: '流派',
        value: v,
        label: '流派',
      ));
    }
    final sortedDecades = decades.toList()..sort((a, b) => b.compareTo(a));
    for (final v in sortedDecades) {
      out.add(FilterChipEntry(
        dimension: 'decade',
        dimensionLabel: '年代',
        value: '$v',
        label: '年代',
        displayLabel: '$v年代',
      ));
    }
    for (final v in albums) {
      out.add(FilterChipEntry(
        dimension: 'album',
        dimensionLabel: '专辑',
        value: v,
        label: '专辑',
      ));
    }
    for (final v in artists) {
      out.add(FilterChipEntry(
        dimension: 'artist',
        dimensionLabel: '歌手',
        value: v,
        label: '歌手',
      ));
    }
    return out;
  }

  /// 转换为服务端查询参数；[favoriteIds] 仅在收藏筛选时传入。
  Map<String, dynamic> toQuery({List<String>? favoriteIds}) {
    final q = <String, dynamic>{};
    final term = query.trim();
    if (term.isNotEmpty) q['q'] = term;
    if (favoritesOnly && favoriteIds != null) {
      q['ids'] = favoriteIds.isEmpty
          ? '__no_favorites__'
          : favoriteIds.join(',');
    }
    if (artists.isNotEmpty) q['artist'] = artists.toList();
    if (categories.isNotEmpty) q['category'] = categories.toList();
    if (langs.isNotEmpty) q['lang'] = langs.toList();
    if (exts.isNotEmpty) q['ext'] = exts.toList();
    if (tags.isNotEmpty) q['tag'] = tags.toList();
    if (genres.isNotEmpty) q['genre'] = genres.toList();
    if (albums.isNotEmpty) q['album'] = albums.toList();
    if (decades.isNotEmpty) {
      q['decade'] = decades.map((e) => '$e').toList();
    }
    if (sort.isNotEmpty && sort != 'default') q['sort'] = sort;
    return q;
  }

  Map<String, dynamic> toJson() => {
        'query': query.trim(),
        'artists': artists.toList(),
        'categories': categories.toList(),
        'langs': langs.toList(),
        'exts': exts.toList(),
        'tags': tags.toList(),
        'genres': genres.toList(),
        'albums': albums.toList(),
        'decades': decades.toList(),
        'sort': sort,
        'favorites_only': favoritesOnly,
      };

  static List<String> _stringList(dynamic raw) {
    if (raw is! List) return <String>[];
    return raw.map((e) => e.toString()).where((e) => e.isNotEmpty).toList();
  }

  static Set<int> _intSet(dynamic raw) {
    if (raw is! List) return <int>{};
    final out = <int>{};
    for (final item in raw) {
      if (item is num) {
        out.add(item.toInt());
      } else {
        final parsed = int.tryParse(item.toString());
        if (parsed != null) out.add(parsed);
      }
    }
    return out;
  }

  factory TrackFilter.fromJson(Map<String, dynamic> json) {
    final sort = (json['sort'] ?? 'default').toString();
    final validSort = kSortOptions.any((o) => o.value == sort) ? sort : 'default';
    final query = (json['query'] ?? '').toString().trim();
    return TrackFilter(
      query: query,
      artists: _stringList(json['artists']).toSet(),
      categories: _stringList(json['categories']).toSet(),
      langs: _stringList(json['langs']).toSet(),
      exts: _stringList(json['exts']).map((e) => e.toLowerCase()).toSet(),
      tags: _stringList(json['tags']).toSet(),
      genres: _stringList(json['genres']).toSet(),
      albums: _stringList(json['albums']).toSet(),
      decades: _intSet(json['decades']),
      sort: validSort,
      favoritesOnly: json['favorites_only'] == true,
    );
  }
}
