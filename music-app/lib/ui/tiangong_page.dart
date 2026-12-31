import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../models/dev_task.dart';
import '../services/api_client.dart';
import '../services/tiangong_controller.dart';
import 'theme.dart';

/// 天工坊全屏页：在 App 内直接提交/修改需求，本机 worker 修改代码并上传试包。
class TiangongPage extends StatefulWidget {
  const TiangongPage({
    super.key,
    required this.api,
    required this.username,
    this.controller,
  });

  final TiangongRemote api;
  final String? username;

  /// 注入用；默认用 api + username 创建。
  final TiangongController? controller;

  @override
  State<TiangongPage> createState() => _TiangongPageState();
}

class _TiangongPageState extends State<TiangongPage>
    with WidgetsBindingObserver {
  late final TiangongController _controller;
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final Set<String> _selectedOptions = {};
  String? _optionsQuestionId;
  String? _threadTaskId;
  int _lastMessageCount = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller = widget.controller ??
        TiangongController(
          remote: widget.api,
          usernameProvider: () => widget.username,
          onToast: _toast,
          onNewWaiting: () => _toast('天工坊有新问题，请到下方确认'),
        );
    _controller.addListener(_onControllerChanged);
    _controller.attach();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_onControllerChanged);
    if (widget.controller == null) _controller.dispose();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _controller.setVisible(true);
      unawaited(_controller.handleAppResumed());
    } else {
      _controller.setVisible(false);
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final task = _controller.current;
    final count = task?.messages.length ?? 0;
    if (task?.id != _threadTaskId) {
      _threadTaskId = task?.id;
      _lastMessageCount = count;
      _selectedOptions.clear();
      _optionsQuestionId = task?.question?.id;
    }
    if (task?.question?.id != _optionsQuestionId) {
      _optionsQuestionId = task?.question?.id;
      _selectedOptions.clear();
    }
    if (count > _lastMessageCount) {
      _lastMessageCount = count;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_scroll.hasClients) return;
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      });
    } else {
      _lastMessageCount = count;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        surfaceTintColor: Colors.transparent,
        title: const Text(
          '天工坊',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: AppColors.textPrimary,
          ),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 14),
            child: Center(
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, _) => Text(
                  _controller.errorMessage ??
                      (_controller.online ? '工坊在线' : '工坊离线 · 等待接入'),
                  style: TextStyle(
                    fontSize: 12,
                    color: _controller.errorMessage != null
                        ? AppColors.warning
                        : _controller.online
                            ? AppColors.success
                            : AppColors.textSecondary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) => _buildBody(),
      ),
    );
  }

  Widget _buildBody() {
    if (!_controller.eligible) {
      return const Center(
        child: Text(
          '当前账号无法使用天工坊',
          style: TextStyle(fontSize: 14, color: AppColors.textSecondary),
        ),
      );
    }
    final task = _controller.current;
    final children = <Widget>[
      _buildToolbar(task),
      if (task == null)
        _buildEmptyIntro()
      else ...[
        ...task.messages.map(_buildMessageRow),
        const SizedBox(height: 8),
        _buildProgress(task),
        ..._buildInteractions(task),
      ],
      const SizedBox(height: 16),
    ];
    return Column(
      children: [
        Expanded(
          child: ListView(
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 8),
            children: children,
          ),
        ),
        SafeArea(
          top: false,
          child: _buildBottomComposer(task),
        ),
      ],
    );
  }

  Widget _buildToolbar(DevTask? task) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Expanded(
            child: Container(
              height: 42,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: AppColors.surfaceHigh,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.border),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  isExpanded: true,
                  value: task?.id,
                  hint: Text(
                    '历史对话 · ${_controller.tasks.length}',
                    style: const TextStyle(
                      fontSize: 13,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  dropdownColor: AppColors.surfaceHigh,
                  icon: const Icon(
                    Icons.expand_more_rounded,
                    color: AppColors.textSecondary,
                  ),
                  items: _controller.tasks.map((t) {
                    final first = t.messages.isEmpty
                        ? t.id
                        : t.messages.first.text;
                    final snippet = first.length > 32
                        ? '${first.substring(0, 32)}…'
                        : first;
                    return DropdownMenuItem<String>(
                      value: t.id,
                      child: Text(
                        '${tiangongStatusLabel(t.status)} · $snippet',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          color: AppColors.textPrimary,
                        ),
                      ),
                    );
                  }).toList(),
                  onChanged: (value) {
                    if (value != null) _controller.selectTask(value);
                  },
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: _controller.startNewConversation,
            style: TextButton.styleFrom(
              foregroundColor: AppColors.accent,
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            child: const Text('新对话'),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyIntro() {
    return Container(
      margin: const EdgeInsets.only(top: 24),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.border),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '想改什么，直接说',
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: AppColors.textPrimary,
            ),
          ),
          SizedBox(height: 8),
          Text(
            '提交后由本机 worker 修改 App 代码、跑测试并打包试包，完成后可在这里下载安装。'
            '例如：「首页播放按钮改成圆形」「设置页加一个关于条目」。正式发布需要你确认验收后申请。',
            style: TextStyle(
              fontSize: 13,
              height: 1.5,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMessageRow(DevMessage msg) {
    final mine = msg.isUser;
    final step = !mine && msg.text.startsWith(tiangongProgressPrefix);
    final body = step
        ? msg.text.substring(tiangongProgressPrefix.length).trim()
        : msg.text;
    final text = step
        ? 'TRAE · $body'
        : mine
            ? '我 · $body'
            : '天工 · $body';
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: EdgeInsets.symmetric(
          horizontal: step ? 10 : 12,
          vertical: step ? 6 : 9,
        ),
        constraints: const BoxConstraints(maxWidth: 340),
        decoration: BoxDecoration(
          color: step
              ? Colors.transparent
              : mine
                  ? AppColors.accent.withValues(alpha: 0.18)
                  : AppColors.surfaceHigh,
          borderRadius: BorderRadius.circular(12),
          border: step ? null : Border.all(color: AppColors.border),
        ),
        child: Text(
          text,
          style: TextStyle(
            fontSize: step ? 11.5 : 13.5,
            height: 1.45,
            color: step
                ? AppColors.textSecondary
                : mine
                    ? AppColors.textPrimary
                    : AppColors.textSecondary,
          ),
        ),
      ),
    );
  }

  String _latestProgress(DevTask task) {
    for (final m in task.messages.reversed) {
      if (!m.isUser && m.text.startsWith(tiangongProgressPrefix)) {
        return m.text.substring(tiangongProgressPrefix.length).trim();
      }
      if (m.isUser) break;
    }
    return '';
  }

  String _progressHint(DevTask task, String latest) {
    switch (task.status) {
      case 'queued':
        return '排队中，等待工坊接手';
      case 'running':
        return latest.isNotEmpty ? latest : 'TRAE 正在开发';
      case 'building':
        return latest.isNotEmpty ? latest : '正在打包测试版';
      case 'testing':
        return '正在运行测试';
      case 'waiting':
        return task.question?.isPermission == true ? '等待你确认操作授权' : '请在下方回复';
      case 'planned':
        return '方案已完成，可继续修改';
      case 'checked':
        return '自检通过，未打包，可继续修改';
      case 'ready':
        return '开发完成，等待验收';
      case 'approved':
        return '已申请发布';
      case 'failed':
        return '任务失败，可补充说明后继续修改';
      case 'cancelled':
        return '任务已取消';
      default:
        return tiangongStatusLabel(task.status);
    }
  }

  Widget _buildProgress(DevTask task) {
    final hint = _progressHint(task, _latestProgress(task));
    final canCancel = TiangongController.statusIsActive(task.status) ||
        task.status == 'ready';
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '进度 · ${tiangongStatusLabel(task.status)}',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '当前进展 · $hint',
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          if (canCancel)
            TextButton(
              onPressed: _controller.busy
                  ? null
                  : () => _controller.cancel(task.id),
              style: TextButton.styleFrom(foregroundColor: AppColors.danger),
              child: const Text('取消任务'),
            ),
        ],
      ),
    );
  }

  List<Widget> _buildInteractions(DevTask task) {
    final out = <Widget>[];
    if (task.status == 'waiting' && task.question != null) {
      out.add(_buildQuestionCard(task, task.question!));
    }
    if (task.status == 'failed') {
      final request = task.messages.reversed
          .where((m) =>
              m.isUser &&
              m.text.trim() != '允许' &&
              m.text.trim() != '拒绝')
          .map((m) => m.text)
          .firstOrNull;
      if (request != null) {
        out.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: OutlinedButton(
              onPressed: _controller.busy
                  ? null
                  : () => _controller.continueTask(task.id, request),
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.accent,
                side: const BorderSide(color: AppColors.accent),
              ),
              child: const Text('重试'),
            ),
          ),
        );
      }
    }
    for (var i = 0; i < task.builds.length; i++) {
      final build = task.builds[i];
      out.add(_buildDownloadButton(build, i));
    }
    if (task.status == 'ready') {
      out.add(_buildReadyCard(task));
    }
    return out;
  }

  Widget _buildQuestionCard(DevTask task, DevQuestion q) {
    final title = switch (q.kind) {
      'single' => '请选择一项',
      'multi' => '可选多项',
      'text' => '请补充说明',
      'permission' => '操作授权',
      _ => '请确认',
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.accent.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: AppColors.textPrimary,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            q.text,
            style: const TextStyle(
              fontSize: 13,
              height: 1.5,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          if (q.isPermission)
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _controller.busy
                        ? null
                        : () => _controller.reply(
                              task.id,
                              q.id,
                              '拒绝',
                              allow: false,
                            ),
                    child: const Text('拒绝'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: _controller.busy
                        ? null
                        : () => _controller.reply(
                              task.id,
                              q.id,
                              '允许',
                              allow: true,
                            ),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.accent,
                    ),
                    child: const Text('确认允许'),
                  ),
                ),
              ],
            )
          else if (q.isText)
            const Text(
              '请在下方输入框补充说明后发送',
              style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
            )
          else ...[
            ...q.options.map((opt) {
              final selected = _selectedOptions.contains(opt);
              return InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: _controller.busy
                    ? null
                    : () => setState(() {
                          if (q.isSingle) {
                            _selectedOptions
                              ..clear()
                              ..add(opt);
                          } else if (selected) {
                            _selectedOptions.remove(opt);
                          } else {
                            _selectedOptions.add(opt);
                          }
                        }),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: [
                      Icon(
                        q.isSingle
                            ? (selected
                                ? Icons.radio_button_checked_rounded
                                : Icons.radio_button_unchecked_rounded)
                            : (selected
                                ? Icons.check_box_rounded
                                : Icons.check_box_outline_blank_rounded),
                        size: 20,
                        color:
                            selected ? AppColors.accent : AppColors.textSecondary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          opt,
                          style: const TextStyle(
                            fontSize: 13,
                            color: AppColors.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: _controller.busy
                  ? null
                  : () {
                      final choices = q.options
                          .where(_selectedOptions.contains)
                          .toList();
                      if (choices.isEmpty) {
                        _toast('请先选择');
                        return;
                      }
                      _controller.reply(task.id, q.id, choices.join('、'));
                    },
              style: FilledButton.styleFrom(backgroundColor: AppColors.accent),
              child: const Text('确认选择'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDownloadButton(DevBuild build, int index) {
    final active = _controller.downloadingBuildId == build.id;
    if (_controller.downloading) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            LinearProgressIndicator(
              value: active ? _controller.downloadProgress : null,
              backgroundColor: AppColors.border,
              color: AppColors.accent,
            ),
            const SizedBox(height: 4),
            Text(
              active
                  ? '正在下载测试包 ${index + 1} · ${(_controller.downloadProgress * 100).round()}%'
                  : '正在下载测试包…',
              style: const TextStyle(
                fontSize: 11.5,
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: OutlinedButton.icon(
        onPressed: () => _controller.downloadAndInstall(build),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.accent,
          side: BorderSide(color: AppColors.accent.withValues(alpha: 0.6)),
        ),
        icon: const Icon(Icons.download_rounded, size: 18),
        label: Text('下载安装测试包 ${index + 1}'),
      ),
    );
  }

  Widget _buildReadyCard(DevTask task) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.success.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '测试通过后可申请发布。若仍需调整，请在下方继续对话。',
            style: TextStyle(
              fontSize: 12.5,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          FilledButton(
            onPressed:
                _controller.busy ? null : () => _controller.approve(task.id),
            style: FilledButton.styleFrom(backgroundColor: AppColors.accent),
            child: const Text('确认验收并申请发布'),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomComposer(DevTask? task) {
    final waitingText =
        task != null && task.isWaiting && task.question != null && task.question!.isText;
    final canContinue = task != null &&
        const {'checked', 'planned', 'ready', 'approved', 'failed', 'cancelled'}
            .contains(task.status);
    String hint;
    String buttonLabel;
    if (waitingText) {
      hint = '补充说明…';
      buttonLabel = '回复';
    } else if (canContinue) {
      hint = '补充说明，继续修改…';
      buttonLabel = '继续修改';
    } else if (task == null) {
      hint = '描述想做的改动…';
      buttonLabel = '发送';
    } else {
      hint = task.status == 'waiting' ? '请先在上方完成确认' : '当前任务进行中';
      buttonLabel = '发送';
    }
    final enabled = !_controller.busy &&
        (task == null || waitingText || canContinue);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: TextField(
              controller: _input,
              enabled: enabled,
              maxLines: 4,
              minLines: 1,
              maxLength: 8192,
              style: const TextStyle(fontSize: 13.5),
              decoration: InputDecoration(
                hintText: hint,
                counterText: '',
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              ),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: enabled ? () => _submitComposer(task, waitingText) : null,
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.accent,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            ),
            child: Text(buttonLabel),
          ),
        ],
      ),
    );
  }

  Future<void> _submitComposer(DevTask? task, bool waitingText) async {
    final text = _input.text.trim();
    if (task == null) {
      if (text.isEmpty) {
        _toast('请填写内容');
        return;
      }
      _input.clear();
      await _controller.createTask(text);
      return;
    }
    if (waitingText && task.question != null) {
      if (text.isEmpty) {
        _toast('请填写内容');
        return;
      }
      _input.clear();
      await _controller.reply(task.id, task.question!.id, text);
      return;
    }
    if (text.isEmpty) {
      _toast('请填写内容');
      return;
    }
    _input.clear();
    await _controller.continueTask(task.id, text);
  }
}
