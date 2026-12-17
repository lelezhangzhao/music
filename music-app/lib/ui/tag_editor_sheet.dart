import 'package:material_ui/material_ui.dart';

import '../models/models.dart';
import '../services/app_controller.dart';
import 'theme.dart';

Future<void> showTagEditorSheet(
  BuildContext context, {
  required AppController controller,
  required List<Track> tracks,
  required Facets? facets,
  required Future<void> Function() onChanged,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => TagEditorSheet(
      controller: controller,
      tracks: tracks,
      facets: facets,
      onChanged: onChanged,
    ),
  );
}

/// 手动标签编辑：支持单首/批量添加标签、移除标签、按账号删除标签。
class TagEditorSheet extends StatefulWidget {
  const TagEditorSheet({
    super.key,
    required this.controller,
    required this.tracks,
    required this.facets,
    required this.onChanged,
  });

  final AppController controller;
  final List<Track> tracks;
  final Facets? facets;
  final Future<void> Function() onChanged;

  @override
  State<TagEditorSheet> createState() => _TagEditorSheetState();
}

class _TagEditorSheetState extends State<TagEditorSheet> {
  final TextEditingController _inputCtrl = TextEditingController();
  final Map<String, Set<String>> _tagsByTrack = <String, Set<String>>{};
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    for (final t in widget.tracks) {
      _tagsByTrack[t.id] = {...t.userTags};
    }
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  bool get _isBatch => widget.tracks.length > 1;

  Set<String> get _currentTags {
    final out = <String>{};
    for (final set in _tagsByTrack.values) {
      out.addAll(set);
    }
    final list = out.toList()..sort();
    return list.toSet();
  }

  String _normalize(String raw) {
    var t = raw.trim();
    while (t.startsWith('#')) {
      t = t.substring(1);
    }
    t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (t.runes.length > 24) {
      t = String.fromCharCodes(t.runes.take(24));
    }
    return t;
  }

  List<String> _suggestions() {
    final existing = _currentTags;
    final out = <String>[];
    final seen = <String>{};
    void addAll(Iterable<String> values) {
      for (final raw in values) {
        final t = _normalize(raw);
        if (t.isEmpty || existing.contains(t) || !seen.add(t)) continue;
        out.add(t);
      }
    }

    addAll(widget.facets?.userTags.map((e) => e.value) ?? const <String>[]);
    addAll(widget.facets?.tags.map((e) => e.value) ?? const <String>[]);
    return out.take(24).toList();
  }

  Future<void> _apply({List<String> add = const [], List<String> remove = const []}) async {
    if (_busy) return;
    final api = widget.controller.api;
    if (api == null) return;
    final ids = widget.tracks.map((t) => t.id).toList();
    final addClean = add.map(_normalize).where((e) => e.isNotEmpty).toList();
    final removeClean = remove.map(_normalize).where((e) => e.isNotEmpty).toList();
    if (addClean.isEmpty && removeClean.isEmpty) return;
    setState(() => _busy = true);
    try {
      await api.updateTrackTags(
        trackIds: ids,
        add: addClean,
        remove: removeClean,
      );
      if (!mounted) return;
      setState(() {
        for (final id in ids) {
          final set = _tagsByTrack.putIfAbsent(id, () => <String>{});
          set.addAll(addClean);
          set.removeAll(removeClean);
        }
      });
      await widget.onChanged();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存标签失败：$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addFromInput() async {
    final tag = _normalize(_inputCtrl.text);
    if (tag.isEmpty) return;
    _inputCtrl.clear();
    await _apply(add: [tag]);
  }

  Future<void> _openDeleteTagDialog() async {
    final initial = <String>{
      ...?widget.facets?.userTags.map((e) => e.value),
      ..._currentTags,
    }.toList()
      ..sort();
    await showDialog<void>(
      context: context,
      builder: (_) => _DeleteTagDialog(
        controller: widget.controller,
        initialTags: initial,
        onChanged: widget.onChanged,
        onDeleted: (tag) {
          if (!mounted) return;
          setState(() {
            for (final set in _tagsByTrack.values) {
              set.remove(tag);
            }
          });
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final viewInsets = MediaQuery.of(context).viewInsets.bottom;
    final maxHeight = MediaQuery.of(context).size.height * 0.78;
    final tags = _currentTags.toList();
    final suggestions = _suggestions();
    final single = widget.tracks.isNotEmpty ? widget.tracks.first : null;
    return Padding(
      padding: EdgeInsets.only(bottom: viewInsets),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Container(
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
            border: Border.all(color: AppColors.border),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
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
                padding: const EdgeInsets.fromLTRB(18, 8, 8, 2),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _isBatch
                            ? '批量打标签 · ${widget.tracks.length} 首'
                            : '编辑标签',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: _busy ? null : _openDeleteTagDialog,
                      icon: const Icon(Icons.delete_outline_rounded, size: 17),
                      label: const Text('删除标签'),
                      style: TextButton.styleFrom(
                        foregroundColor: AppColors.danger,
                      ),
                    ),
                  ],
                ),
              ),
              if (single != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 0, 18, 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      _isBatch
                          ? '将为所选 ${widget.tracks.length} 首歌曲统一添加/移除标签'
                          : '${single.displayTitle} · ${single.displayArtist}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                ),
              if (_busy)
                const LinearProgressIndicator(
                  minHeight: 2,
                  color: AppColors.accent,
                  backgroundColor: AppColors.surfaceHigh,
                ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(18, 10, 18, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '当前标签',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 8),
                      if (tags.isEmpty)
                        const Text(
                          '还没有标签，添加一个属于你的标签吧',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: AppColors.textSecondary,
                          ),
                        )
                      else
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final tag in tags)
                              InputChip(
                                label: Text(
                                  '#$tag',
                                  style: const TextStyle(
                                    fontSize: 12.5,
                                    color: AppColors.accent2,
                                  ),
                                ),
                                onDeleted: _busy
                                    ? null
                                    : () => _apply(remove: [tag]),
                                deleteIconColor: AppColors.accent2,
                                backgroundColor:
                                    AppColors.accent2.withValues(alpha: 0.14),
                                side: BorderSide(
                                  color: AppColors.accent2.withValues(alpha: 0.5),
                                ),
                                visualDensity: VisualDensity.compact,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                              ),
                          ],
                        ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _inputCtrl,
                              textInputAction: TextInputAction.done,
                              onSubmitted: (_) => _addFromInput(),
                              style: const TextStyle(
                                color: AppColors.textPrimary,
                                fontSize: 13.5,
                              ),
                              decoration: const InputDecoration(
                                hintText: '输入新标签，例如：深夜 / 通勤',
                                isDense: true,
                                contentPadding: EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 11,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed: _busy ? null : _addFromInput,
                            child: const Text('添加'),
                          ),
                        ],
                      ),
                      if (suggestions.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        const Text(
                          '快捷添加',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final tag in suggestions)
                              ActionChip(
                                label: Text(
                                  '+ $tag',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: AppColors.textSecondary,
                                  ),
                                ),
                                onPressed:
                                    _busy ? null : () => _apply(add: [tag]),
                                backgroundColor: AppColors.surfaceHigh,
                                side: const BorderSide(color: AppColors.border),
                                visualDensity: VisualDensity.compact,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeleteTagDialog extends StatefulWidget {
  const _DeleteTagDialog({
    required this.controller,
    required this.initialTags,
    required this.onChanged,
    required this.onDeleted,
  });

  final AppController controller;
  final List<String> initialTags;
  final Future<void> Function() onChanged;
  final void Function(String tag) onDeleted;

  @override
  State<_DeleteTagDialog> createState() => _DeleteTagDialogState();
}

class _DeleteTagDialogState extends State<_DeleteTagDialog> {
  late List<String> _tags;
  String? _busyTag;

  @override
  void initState() {
    super.initState();
    _tags = [...widget.initialTags];
  }

  Future<void> _delete(String tag) async {
    final api = widget.controller.api;
    if (api == null || _busyTag != null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('删除标签',
            style: TextStyle(color: AppColors.textPrimary, fontSize: 16)),
        content: Text(
          '将从当前账号的所有歌曲中移除标签「#$tag」，确定继续吗？',
          style: const TextStyle(color: AppColors.textSecondary, fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => _busyTag = tag);
    try {
      await api.deleteUserTag(tag);
      if (!mounted) return;
      setState(() {
        _tags.remove(tag);
        _busyTag = null;
      });
      widget.onDeleted(tag);
      await widget.onChanged();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyTag = null);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除标签失败：$e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: AppColors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 420, maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 10, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      '我的标签',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded,
                        color: AppColors.textSecondary, size: 20),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const Padding(
                padding: EdgeInsets.only(right: 8, bottom: 6),
                child: Text(
                  '这里只列出当前账号手动创建的标签；删除后对所有歌曲生效。',
                  style: TextStyle(
                    fontSize: 12,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
              Flexible(
                child: _tags.isEmpty
                    ? const Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Center(
                          child: Text(
                            '当前账号还没有手动标签',
                            style: TextStyle(
                              fontSize: 13,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ),
                      )
                    : ListView.builder(
                        shrinkWrap: true,
                        itemCount: _tags.length,
                        itemBuilder: (context, index) {
                          final tag = _tags[index];
                          final busy = _busyTag == tag;
                          return ListTile(
                            dense: true,
                            contentPadding: const EdgeInsets.only(left: 4, right: 4),
                            title: Text(
                              '#$tag',
                              style: const TextStyle(
                                fontSize: 14,
                                color: AppColors.accent2,
                              ),
                            ),
                            trailing: busy
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: AppColors.accent,
                                    ),
                                  )
                                : IconButton(
                                    tooltip: '删除标签',
                                    icon: const Icon(
                                      Icons.delete_outline_rounded,
                                      color: AppColors.danger,
                                      size: 20,
                                    ),
                                    onPressed: () => _delete(tag),
                                  ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

