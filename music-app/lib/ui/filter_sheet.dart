import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../models/models.dart';
import '../models/track_filter.dart';
import '../services/app_controller.dart';
import 'artist_picker.dart';
import 'theme.dart';

Future<TrackFilter?> showFilterSheet(
  BuildContext context, {
  required AppController controller,
  required TrackFilter filter,
  Facets? initialFacets,
}) {
  return showModalBottomSheet<TrackFilter>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => FilterSheet(
      controller: controller,
      initialFilter: filter,
      initialFacets: initialFacets,
    ),
  );
}

class FilterSheet extends StatefulWidget {
  const FilterSheet({
    super.key,
    required this.controller,
    required this.initialFilter,
    this.initialFacets,
  });

  final AppController controller;
  final TrackFilter initialFilter;

  /// 预置分面数据（测试/离线复用）；不为空时面板先按它渲染再刷新。
  final Facets? initialFacets;

  @override
  State<FilterSheet> createState() => _FilterSheetState();
}

class _FilterSheetState extends State<FilterSheet> {
  late TrackFilter _filter;
  final TextEditingController _albumCtrl = TextEditingController();
  Facets? _facets;
  bool _loading = true;
  String? _error;
  bool _albumsExpanded = false;
  int _seq = 0;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _filter = widget.initialFilter.clone();
    _facets = widget.initialFacets;
    _loading = widget.initialFacets == null;
    _loadFacets();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _albumCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadFacets() async {
    final api = widget.controller.api;
    if (api == null) return;
    final seq = ++_seq;
    setState(() {
      if (_facets == null) _loading = true;
      _error = null;
    });
    try {
      final ids = _filter.favoritesOnly
          ? widget.controller.favorites.keys.toList()
          : null;
      final f =
          await api.facets(filterQuery: _filter.toQuery(favoriteIds: ids));
      if (!mounted || seq != _seq) return;
      setState(() {
        _facets = f;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  void _scheduleReload() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 180), () {
      if (mounted) _loadFacets();
    });
  }

  void _toggle(Set<String> set, String value, {bool lowercase = false}) {
    final v = lowercase ? value.toLowerCase() : value;
    setState(() {
      if (!set.remove(v)) set.add(v);
    });
    _scheduleReload();
  }

  void _reset() {
    final keepFavorites = _filter.favoritesOnly;
    setState(() {
      _filter.clearDimensions();
      _filter.favoritesOnly = keepFavorites;
    });
    _scheduleReload();
  }

  Future<void> _pickArtists() async {
    final api = widget.controller.api;
    if (api == null) return;
    final picked = await Navigator.of(context).push<Set<String>>(
      MaterialPageRoute(
        builder: (_) => ArtistPickerPage(api: api, selected: _filter.artists),
      ),
    );
    if (!mounted || picked == null) return;
    setState(() {
      _filter.artists
        ..clear()
        ..addAll(picked);
    });
    _scheduleReload();
  }

  @override
  Widget build(BuildContext context) {
    final viewInsets = MediaQuery.of(context).viewInsets.bottom;
    final height = MediaQuery.of(context).size.height * 0.88;
    return Padding(
      padding: EdgeInsets.only(bottom: viewInsets),
      child: Container(
        height: height,
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: AppColors.border,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 8, 4),
              child: Row(
                children: [
                  const Text(
                    '筛选',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: _reset,
                    child: const Text('重置'),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: AppColors.border),
            Expanded(child: _buildBody()),
            _buildFooter(),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading && _facets == null) {
      return const Center(
        child: CircularProgressIndicator(color: AppColors.accent),
      );
    }
    if (_facets == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.cloud_off_rounded,
                size: 40, color: AppColors.textSecondary),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Text(
                '加载筛选项失败\n${_error ?? ''}',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppColors.textSecondary,
                ),
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: _loadFacets, child: const Text('重试')),
          ],
        ),
      );
    }
    final f = _facets!;
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
      children: [
        _buildArtistsSection(),
        _section(
          title: '分类',
          items: f.categories,
          selected: _filter.categories,
          dim: 'category',
        ),
        _buildLangSection(f),
        _section(
          title: '格式',
          items: f.exts,
          selected: _filter.exts,
          dim: 'ext',
          labelOf: (item) => item.value.toUpperCase(),
          lowercase: true,
        ),
        _buildTagsSection(f),
        if (f.genres.isNotEmpty)
          _section(
            title: '流派',
            items: f.genres,
            selected: _filter.genres,
            dim: 'genre',
          ),
        if (f.decades.isNotEmpty) _buildDecadesSection(f),
        if (f.albums.isNotEmpty) _buildAlbumsSection(f),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '分面计数刷新失败：$_error',
              style: const TextStyle(fontSize: 11.5, color: AppColors.danger),
            ),
          ),
      ],
    );
  }

  /// 语种分面：按固定语种顺序展示；旧曲库还没有「轻音乐」数据时保留占位置灰。
  Widget _buildLangSection(Facets f) {
    if (f.langs.isEmpty) return const SizedBox.shrink();
    final items = langFacetsForPanel(f.langs);
    final missing = <String>[
      for (final item in items)
        if (!isLangFacetAvailable(item)) item.value,
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _SectionTitle(title: '语种', selectedCount: _filter.langs.length),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final item in items)
                _FacetChip(
                  label: item.displayLabel,
                  count: item.count,
                  selected: _filter.langs.contains(item.value),
                  // 已选中的旧值（如旧曲库选过的语种）仍可点掉。
                  enabled: isLangFacetAvailable(item) ||
                      _filter.langs.contains(item.value),
                  onTap: () => _toggle(_filter.langs, item.value),
                ),
            ],
          ),
          if (missing.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '当前曲库暂无「${missing.join('、')}」数据，曲库更新后可选',
              style: const TextStyle(
                fontSize: 11.5,
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _section({
    required String title,
    required List<FacetItem> items,
    required Set<String> selected,
    required String dim,
    String Function(FacetItem)? labelOf,
    bool lowercase = false,
  }) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _SectionTitle(title: title, selectedCount: selected.length),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final item in items)
                _FacetChip(
                  label:
                      labelOf != null ? labelOf(item) : item.displayLabel,
                  count: item.count,
                  selected: selected.contains(
                      lowercase ? item.value.toLowerCase() : item.value),
                  onTap: () => _toggle(selected, item.value, lowercase: lowercase),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTagsSection(Facets f) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _SectionTitle(title: '标签', selectedCount: _filter.tags.length),
          const SizedBox(height: 8),
          if (f.tags.isEmpty)
            const Text(
              '暂无标签',
              style: TextStyle(fontSize: 12.5, color: AppColors.textSecondary),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final item in f.tags)
                  _FacetChip(
                    label: item.value,
                    prefix: '#',
                    count: item.count,
                    selected: _filter.tags.contains(item.value),
                    onTap: () => _toggle(_filter.tags, item.value),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildDecadesSection(Facets f) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _SectionTitle(title: '年代', selectedCount: _filter.decades.length),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final item in f.decades)
                _FacetChip(
                  label: item.label.isNotEmpty ? item.label : '${item.value}年代',
                  count: item.count,
                  selected: _filter.decades
                      .contains(int.tryParse(item.value) ?? -1),
                  onTap: () {
                    final d = int.tryParse(item.value);
                    if (d == null) return;
                    setState(() {
                      if (!_filter.decades.remove(d)) _filter.decades.add(d);
                    });
                    _scheduleReload();
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAlbumsSection(Facets f) {
    final keyword = _albumCtrl.text.trim().toLowerCase();
    final items = keyword.isEmpty
        ? f.albums
        : f.albums
            .where((e) => e.value.toLowerCase().contains(keyword))
            .toList();
    final extras = _filter.albums
        .where((s) => !items.any((e) => e.value == s))
        .toList();
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _albumsExpanded = !_albumsExpanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  const Text(
                    '专辑',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  if (_filter.albums.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Text(
                      '已选 ${_filter.albums.length}',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppColors.accent,
                      ),
                    ),
                  ],
                  const Spacer(),
                  Text(
                    '${f.albums.length} 张',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    _albumsExpanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 20,
                    color: AppColors.textSecondary,
                  ),
                ],
              ),
            ),
          ),
          if (_albumsExpanded) ...[
            const SizedBox(height: 6),
            TextField(
              controller: _albumCtrl,
              onChanged: (_) => setState(() {}),
              style: const TextStyle(
                color: AppColors.textPrimary,
                fontSize: 13,
              ),
              decoration: const InputDecoration(
                hintText: '搜索专辑',
                isDense: true,
                contentPadding:
                    EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                prefixIcon: Icon(
                  Icons.search_rounded,
                  size: 18,
                  color: AppColors.textSecondary,
                ),
              ),
            ),
            const SizedBox(height: 8),
            if (items.isEmpty && extras.isEmpty)
              const Text(
                '没有找到匹配的专辑',
                style:
                    TextStyle(fontSize: 12.5, color: AppColors.textSecondary),
              )
            else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final s in extras)
                    _FacetChip(
                      label: s,
                      selected: _filter.albums.contains(s),
                      onTap: () => _toggle(_filter.albums, s),
                    ),
                  for (final item in items.take(120))
                    _FacetChip(
                      label: item.value,
                      count: item.count,
                      selected: _filter.albums.contains(item.value),
                      onTap: () => _toggle(_filter.albums, item.value),
                    ),
                  if (items.length > 120)
                    const Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: Text(
                        '仅显示前 120 张，可用搜索缩小范围',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildArtistsSection() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _SectionTitle(title: '歌手', selectedCount: _filter.artists.length),
          if (_filter.artists.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final a in _filter.artists)
                  InputChip(
                    label: Text(
                      a,
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: AppColors.accent,
                      ),
                    ),
                    onDeleted: () {
                      setState(() => _filter.artists.remove(a));
                      _scheduleReload();
                    },
                    deleteIconColor: AppColors.accent,
                    backgroundColor: AppColors.accent.withValues(alpha: 0.18),
                    side: BorderSide(color: AppColors.accent.withValues(alpha: 0.6)),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _pickArtists,
            icon: const Icon(Icons.person_search_rounded, size: 18),
            label: Text(
              _filter.artists.isEmpty
                  ? '选择歌手（A-Z / 搜索 / 多选）'
                  : '修改已选歌手',
            ),
            style: OutlinedButton.styleFrom(
              foregroundColor: AppColors.accent,
              side: const BorderSide(color: AppColors.border),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              textStyle: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFooter() {
    final total = _facets?.total;
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 12),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            Text(
              total == null ? '统计中…' : '符合条件 $total 首',
              style: const TextStyle(
                fontSize: 13,
                color: AppColors.textSecondary,
              ),
            ),
            const Spacer(),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(_filter),
              child: Text(total == null ? '查看结果' : '查看 $total 首结果'),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.title, this.selectedCount = 0});

  final String title;
  final int selectedCount;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Text(
          title,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: AppColors.textPrimary,
          ),
        ),
        if (selectedCount > 0) ...[
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: AppColors.accent.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              '$selectedCount',
              style: const TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: AppColors.accent,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _FacetChip extends StatelessWidget {
  const _FacetChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.count,
    this.prefix,
    this.enabled = true,
  });

  final String label;
  final int? count;
  final String? prefix;
  final bool selected;

  /// 不可用时置灰不可点（如旧曲库尚无该语种分面数据）。
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final maxWidth = MediaQuery.of(context).size.width - 90;
    final active = selected && enabled;
    final fgColor = active
        ? AppColors.accent
        : AppColors.textSecondary.withValues(alpha: enabled ? 1 : 0.45);
    return Material(
      color: active
          ? AppColors.accent.withValues(alpha: 0.2)
          : (enabled ? AppColors.surfaceHigh : AppColors.surface),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: enabled ? onTap : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: active
                  ? AppColors.accent.withValues(alpha: 0.8)
                  : (enabled
                      ? AppColors.border
                      : AppColors.border.withValues(alpha: 0.5)),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (active) ...[
                const Icon(Icons.check_rounded,
                    size: 13, color: AppColors.accent),
                const SizedBox(width: 3),
              ],
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxWidth),
                child: Text(
                  '${prefix ?? ''}$label',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    color: fgColor,
                  ),
                ),
              ),
              if (count != null) ...[
                const SizedBox(width: 4),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: active
                        ? AppColors.accent.withValues(alpha: 0.85)
                        : AppColors.textSecondary
                            .withValues(alpha: enabled ? 0.75 : 0.35),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

