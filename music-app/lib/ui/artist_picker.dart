import 'package:material_ui/material_ui.dart';

import '../models/models.dart';
import '../services/api_client.dart';
import 'theme.dart';

/// 歌手选择页：支持多人拆分后的歌手列表、搜索、A-Z 首字母过滤与多选。
class ArtistPickerPage extends StatefulWidget {
  const ArtistPickerPage({
    super.key,
    required this.api,
    required this.selected,
  });

  final ApiClient api;
  final Set<String> selected;

  @override
  State<ArtistPickerPage> createState() => _ArtistPickerPageState();
}

class _ArtistPickerPageState extends State<ArtistPickerPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  final Set<String> _selected = <String>{};

  List<ArtistCount> _all = <ArtistCount>[];
  bool _loading = true;
  String? _error;
  String _query = '';
  String? _letter;

  static const List<String> _letters = [
    'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M',
    'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z', '#',
  ];

  @override
  void initState() {
    super.initState();
    _selected.addAll(widget.selected);
    _load();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.api.artists(limit: 5000);
      if (!mounted) return;
      setState(() {
        _all = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  String _initialOf(ArtistCount a) {
    final raw = a.initial.trim().toUpperCase();
    if (raw.length == 1 && raw.codeUnitAt(0) >= 65 && raw.codeUnitAt(0) <= 90) {
      return raw;
    }
    return '#';
  }

  Map<String, List<ArtistCount>> _groups() {
    final q = _query.trim().toLowerCase();
    final map = <String, List<ArtistCount>>{};
    for (final a in _all) {
      final initial = _initialOf(a);
      if (_letter != null && _letter != initial) continue;
      if (q.isNotEmpty && !a.artist.toLowerCase().contains(q)) continue;
      map.putIfAbsent(initial, () => <ArtistCount>[]).add(a);
    }
    final keys = map.keys.toList()
      ..sort((a, b) {
        if (a == '#') return 1;
        if (b == '#') return -1;
        return a.compareTo(b);
      });
    return {for (final k in keys) k: map[k]!};
  }

  void _toggle(ArtistCount a) {
    setState(() {
      if (!_selected.remove(a.artist)) {
        _selected.add(a.artist);
      }
    });
  }

  void _selectAllVisible(Map<String, List<ArtistCount>> groups) {
    setState(() {
      for (final list in groups.values) {
        for (final a in list) {
          _selected.add(a.artist);
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final groups = _groups();
    final items = <Object>[];
    for (final entry in groups.entries) {
      items.add(entry.key);
      items.addAll(entry.value);
    }
    final totalCount = groups.values.fold<int>(0, (s, l) => s + l.length);
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.surface,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.close_rounded, color: AppColors.textPrimary),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: const Text(
          '选择歌手',
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        actions: [
          if (items.isNotEmpty)
            TextButton(
              onPressed: () => _selectAllVisible(groups),
              child: const Text('全选当前'),
            ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (v) => setState(() => _query = v),
              style: const TextStyle(color: AppColors.textPrimary),
              decoration: InputDecoration(
                hintText: '搜索歌手',
                prefixIcon: const Icon(
                  Icons.search_rounded,
                  color: AppColors.textSecondary,
                ),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(
                          Icons.close_rounded,
                          color: AppColors.textSecondary,
                          size: 20,
                        ),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _query = '');
                        },
                      ),
              ),
            ),
          ),
          if (_letter != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 2),
              child: Row(
                children: [
                  Text(
                    '首字母：$_letter',
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: AppColors.accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: () => setState(() => _letter = null),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('查看全部', style: TextStyle(fontSize: 12)),
                  ),
                  const Spacer(),
                  Text(
                    '$totalCount 位歌手',
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          Expanded(child: _buildList(items)),
          _buildBottomBar(),
        ],
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
      floatingActionButton: _buildIndexBar(),
    );
  }

  Widget _buildList(List<Object> items) {
    if (_loading) {
      return const Center(
        child: CircularProgressIndicator(color: AppColors.accent),
      );
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_off_rounded,
                  size: 40, color: AppColors.textSecondary),
              const SizedBox(height: 10),
              Text(
                '加载歌手失败\n$_error',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton(onPressed: _load, child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    if (items.isEmpty) {
      return const Center(
        child: Text(
          '没有找到匹配的歌手',
          style: TextStyle(fontSize: 14, color: AppColors.textSecondary),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(8, 4, 44, 16),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        if (item is String) {
          return Container(
            height: 30,
            padding: const EdgeInsets.only(left: 8),
            alignment: Alignment.centerLeft,
            child: Text(
              item,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: AppColors.accent,
              ),
            ),
          );
        }
        final artist = item as ArtistCount;
        final checked = _selected.contains(artist.artist);
        return SizedBox(
          height: 50,
          child: Material(
            color: checked
                ? AppColors.accent.withValues(alpha: 0.12)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => _toggle(artist),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    Container(
                      width: 22,
                      height: 22,
                      decoration: BoxDecoration(
                        color: checked ? AppColors.accent : Colors.transparent,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: checked ? AppColors.accent : AppColors.border,
                          width: 1.5,
                        ),
                      ),
                      child: checked
                          ? const Icon(Icons.check_rounded,
                              size: 16, color: Colors.white)
                          : null,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        artist.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight:
                              checked ? FontWeight.w600 : FontWeight.w500,
                          color: checked
                              ? AppColors.accent
                              : AppColors.textPrimary,
                        ),
                      ),
                    ),
                    Text(
                      '${artist.count} 首',
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildBottomBar() {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 10),
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            Text(
              '已选 ${_selected.length} 位',
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: AppColors.accent,
              ),
            ),
            if (_selected.isNotEmpty) ...[
              const SizedBox(width: 4),
              TextButton(
                onPressed: () => setState(_selected.clear),
                child: const Text('清空', style: TextStyle(fontSize: 12.5)),
              ),
            ],
            const Spacer(),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(<String>{..._selected}),
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildIndexBar() {
    if (_loading || _error != null) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(bottom: 68),
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 4),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final letter in _letters)
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () {
                setState(() {
                  _letter = _letter == letter ? null : letter;
                });
              },
              child: Container(
                width: 20,
                height: 17,
                alignment: Alignment.center,
                child: Text(
                  letter,
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    color: _letter == letter
                        ? AppColors.accent
                        : AppColors.textSecondary,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
