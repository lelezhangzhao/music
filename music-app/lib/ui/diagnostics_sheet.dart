import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../services/connection_manager.dart';
import '../services/p2p_connection.dart';
import '../services/p2p_diagnostics.dart';
import '../services/tcp_probe.dart';
import '../services/transcode_client.dart';
import '../stream/stream_policy.dart';
import 'theme.dart';

Future<void> showDiagnosticsSheet(
  BuildContext context, {
  required ConnectionManager connection,
  StreamPolicy? policy,
  TranscodeClient? transcode,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => DiagnosticsSheet(
      connection: connection,
      policy: policy,
      transcode: transcode,
    ),
  );
}

/// 连接诊断底部弹层：展示链路状态、选路/流量详情、NAT 诊断与省流转码策略，
/// 支持刷新、立即重连与复制诊断文本。
class DiagnosticsSheet extends StatefulWidget {
  const DiagnosticsSheet({
    super.key,
    required this.connection,
    this.policy,
    this.transcode,
  });

  final ConnectionManager connection;
  final StreamPolicy? policy;
  final TranscodeClient? transcode;

  @override
  State<DiagnosticsSheet> createState() => _DiagnosticsSheetState();
}

class _DiagnosticsSheetState extends State<DiagnosticsSheet> {
  bool _refreshing = false;
  TranscodeStatus? _transcodeStatus;
  NatReport? _localNat;
  TcpProbeResult? _tcp;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_refreshAll());
    });
  }

  Future<void> _refreshAll() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    final connection = widget.connection;
    final transcoder = widget.transcode;
    final policy = widget.policy;
    final baseUri = Uri.tryParse(connection.api.baseUrl);
    final host = baseUri?.host ?? '';
    final port = baseUri == null || baseUri.host.isEmpty
        ? 0
        : (baseUri.hasPort
            ? baseUri.port
            : (baseUri.scheme == 'https' ? 443 : 80));
    final tasks = <Future<void>>[
      connection.refreshDiagnostics().catchError((Object _) {}),
      connection.refreshAgentNat().catchError((Object _) {}),
      () async {
        if (transcoder == null) return;
        try {
          final status = await transcoder.refreshStatus();
          if (!mounted) return;
          setState(() {
            _transcodeStatus = status;
            if (status != null) policy?.transcodeSupported = status.available;
          });
        } catch (_) {}
      }(),
      () async {
        try {
          final report = await probeNat(
            defaultStunUrls,
            timeout: const Duration(seconds: 4),
          );
          if (!mounted) return;
          setState(() => _localNat = report);
        } catch (_) {}
      }(),
      if (host.isNotEmpty && port > 0)
        () async {
          try {
            final result = await probeTcp(
              host,
              port,
              timeout: const Duration(seconds: 2),
            );
            if (!mounted) return;
            setState(() => _tcp = result);
          } catch (_) {}
        }(),
    ];
    await Future.wait(tasks);
    if (!mounted) return;
    setState(() => _refreshing = false);
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          border: Border.all(color: AppColors.border),
        ),
        child: SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.86,
            ),
            child: AnimatedBuilder(
              animation: Listenable.merge(<Listenable>[
                widget.connection,
                if (widget.policy != null) widget.policy!,
              ]),
              builder: (context, _) => _buildBody(context),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final connection = widget.connection;
    final policy = widget.policy;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Center(
            child: Container(
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: AppColors.border,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              const Expanded(
                child: Text(
                  '连接诊断',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                  ),
                ),
              ),
              if (_refreshing)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: AppColors.accent,
                    ),
                  ),
                )
              else
                IconButton(
                  tooltip: '刷新诊断',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => unawaited(_refreshAll()),
                  icon: const Icon(
                    Icons.refresh_rounded,
                    size: 20,
                    color: AppColors.textSecondary,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          _buildLinkCard(connection),
          const SizedBox(height: 10),
          _buildLinkDetailCard(connection),
          const SizedBox(height: 10),
          _buildNatCard(connection),
          const SizedBox(height: 10),
          _buildPolicyCard(policy),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _refreshing ? null : () => unawaited(_refreshAll()),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('刷新诊断'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: connection.isConnected
                      ? null
                      : () => unawaited(connection.reconnectNow()),
                  icon: const Icon(Icons.sync_rounded, size: 18),
                  label: const Text('立即重连'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.accent,
                    side: BorderSide(
                      color: AppColors.accent.withValues(alpha: 0.5),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Center(
            child: TextButton.icon(
              onPressed: () => unawaited(_copyDiagnostics()),
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: const Text('复制诊断文本'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _card({
    required String title,
    required IconData icon,
    Color iconColor = AppColors.accent,
    required List<Widget> children,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 17, color: iconColor),
              const SizedBox(width: 8),
              Text(
                title,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    );
  }

  Widget _row(String label, String value, {Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 86,
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.35,
                color: AppColors.textSecondary,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value.isEmpty ? '—' : value,
              style: TextStyle(
                fontSize: 12,
                height: 1.35,
                fontWeight: FontWeight.w500,
                color: valueColor ?? AppColors.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLinkCard(ConnectionManager connection) {
    final err = connection.error;
    return _card(
      title: '链路状态',
      icon: Icons.wifi_tethering_rounded,
      iconColor: connection.isConnected ? AppColors.success : AppColors.warning,
      children: [
        _row(
          '连接状态',
          _statusLabel(connection),
          valueColor:
              connection.isConnected ? AppColors.success : AppColors.warning,
        ),
        _row(
          '链路模式',
          connection.mode == LinkMode.relay
              ? '中继（TURN）'
              : connection.mode == LinkMode.direct
                  ? 'P2P 直连'
                  : '未知',
        ),
        _row('Agent ID', connection.agentId ?? ''),
        _row('服务器', _hostOf(connection.api.baseUrl)),
        _row(
          '建链耗时',
          connection.lastConnectMs == null
              ? '—'
              : '${connection.lastConnectMs} ms',
        ),
        _row(
          '最近检测',
          connection.lastDetectMs == null
              ? '—'
              : '${connection.lastDetectMs} ms',
        ),
        if (err != null && err.isNotEmpty)
          _row('错误信息', err, valueColor: AppColors.danger),
      ],
    );
  }

  Widget _buildLinkDetailCard(ConnectionManager connection) {
    final info = connection.linkInfo;
    if (info == null || !info.hasPair) {
      return _card(
        title: '选路详情',
        icon: Icons.alt_route_rounded,
        children: const [
          Text(
            '暂无候选对信息（连接建立后自动采集，可点击刷新诊断重试）。',
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      );
    }
    return _card(
      title: '选路详情',
      icon: Icons.alt_route_rounded,
      iconColor: info.isRelay ? AppColors.warning : AppColors.success,
      children: [
        _row(
          '本地候选',
          _endpointText(info.localType, info.localProto, info.localAddrMasked),
        ),
        _row(
          '远端候选',
          _endpointText(
            info.remoteType,
            info.remoteProto,
            info.remoteAddrMasked,
          ),
        ),
        _row('往返延迟', info.rttMs >= 0 ? '${info.rttMs} ms' : '—'),
        _row(
          '流量统计',
          '↑ ${_formatBytes(info.bytesSent)} · ↓ ${_formatBytes(info.bytesReceived)}',
        ),
        _row('传输状态', info.transportState),
        _row(
          '候选对',
          '${info.candidatePairCount} 个 · '
              '${info.fromSelectedPair ? 'selected pair' : 'nominated 推断'}',
        ),
        _row('本地候选统计', info.localCandidateTypes),
        _row('远端候选统计', info.remoteCandidateTypes),
        _row('采集时间', _formatTime(info.at)),
      ],
    );
  }

  Widget _buildNatCard(ConnectionManager connection) {
    final agentNat = connection.natReport;
    final String agentText;
    if (agentNat == null ||
        (connection.natType.isEmpty && agentNat.kind == NatKind.unknown)) {
      agentText = '未上报（旧版 Agent 或尚未刷新）';
    } else {
      final raw = connection.natType.isEmpty ? '' : ' [${connection.natType}]';
      agentText = '${agentNat.describe()}$raw';
    }
    final localNat = _localNat;
    final String localText;
    if (localNat != null) {
      localText = localNat.describe();
    } else if (_refreshing) {
      localText = '探测中…';
    } else {
      localText = '—';
    }
    final tcp = _tcp;
    final String tcpText;
    if (tcp != null) {
      tcpText = '${tcp.endpoint} ${tcp.label}';
    } else if (_refreshing) {
      tcpText = '探测中…';
    } else {
      tcpText = '—';
    }
    return _card(
      title: 'NAT 诊断',
      icon: Icons.public_rounded,
      iconColor: AppColors.accent2,
      children: [
        _row('Agent NAT', agentText),
        _row('本机 STUN', localText),
        _row(
          '信令 TCP',
          tcpText,
          valueColor: tcp == null
              ? null
              : (tcp.ok ? AppColors.success : AppColors.danger),
        ),
        const SizedBox(height: 4),
        const Text(
          '本机 STUN 仅使用公共 STUN 服务器判断锥形/对称 NAT；信令 TCP 用于排查服务器可达性。',
          style: TextStyle(
            fontSize: 11,
            height: 1.4,
            color: AppColors.textSecondary,
          ),
        ),
      ],
    );
  }

  Widget _buildPolicyCard(StreamPolicy? policy) {
    if (policy == null) {
      return _card(
        title: '省流转码',
        icon: Icons.tune_rounded,
        children: const [
          Text(
            '未启用质量策略。',
            style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
          ),
        ],
      );
    }
    final status = _transcodeStatus;
    final transcoder = widget.transcode;
    final String capability;
    if (transcoder == null) {
      capability = '未接入转码客户端';
    } else if (transcoder.unsupported) {
      capability = '当前 Agent 不支持转码接口';
    } else if (status == null) {
      capability = '未知（待探测）';
    } else if (!status.enabled) {
      capability = 'Agent 未启用转码';
    } else if (!status.available) {
      capability = '不可用（未找到 ffmpeg）';
    } else {
      final profiles = status.profiles.isEmpty
          ? ''
          : ' · 档位 ${status.profiles.map((p) => '${p.name}${p.bitrateKbps > 0 ? ' ${p.bitrateKbps}kbps' : ''}').join(' / ')}';
      capability = '可用$profiles';
    }
    final cacheText = status == null
        ? '—'
        : '${status.cachedCount} 首 · ${_formatBytes(status.cachedBytes)}'
            '${status.maxBytes > 0 ? ' / ${_formatBytes(status.maxBytes)}' : ''}'
            '${status.inflight > 0 ? ' · 转码中 ${status.inflight}' : ''}';
    return _card(
      title: '省流转码',
      icon: Icons.tune_rounded,
      children: [
        _row('当前策略', policy.describe()),
        _row('Agent 转码', capability),
        _row('转码缓存', cacheText),
        const SizedBox(height: 4),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text(
            '中继省流',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
            ),
          ),
          subtitle: const Text(
            '中继链路下收藏重曲目按 128K low 变体播放（非收藏一律 128K）',
            style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
          ),
          value: policy.relayLowBitrate,
          onChanged: (value) => policy.relayLowBitrate = value,
        ),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text(
            '强制省流',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
            ),
          ),
          subtitle: const Text(
            '直连时重曲目也请求 low 变体',
            style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
          ),
          value: policy.forceLow,
          onChanged: (value) => policy.forceLow = value,
        ),
      ],
    );
  }

  Future<void> _copyDiagnostics() async {
    try {
      await Clipboard.setData(ClipboardData(text: _buildDiagnosticText()));
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('诊断信息已复制'),
          duration: Duration(seconds: 2),
        ),
      );
    } catch (_) {}
  }

  String _buildDiagnosticText() {
    final connection = widget.connection;
    final policy = widget.policy;
    final lines = <String>[
      '===== 音乐 App 连接诊断 =====',
      '时间: ${_formatTime(DateTime.now().millisecondsSinceEpoch)}',
      '服务器: ${connection.api.baseUrl}',
      '状态: ${_statusLabel(connection)}',
      '链路模式: ${connection.mode.name}',
      'Agent: ${connection.agentId ?? ''}',
      '建链耗时: ${connection.lastConnectMs ?? '-'} ms',
      '最近检测: ${connection.lastDetectMs ?? '-'} ms',
    ];
    if (connection.error != null && connection.error!.isNotEmpty) {
      lines.add('错误: ${connection.error}');
    }
    final info = connection.linkInfo;
    if (info != null) {
      lines.add('--- 选路 ---');
      lines.add(
        '本地: ${_endpointText(info.localType, info.localProto, info.localAddrMasked)}',
      );
      lines.add(
        '远端: ${_endpointText(info.remoteType, info.remoteProto, info.remoteAddrMasked)}',
      );
      lines.add('RTT: ${info.rttMs >= 0 ? '${info.rttMs}ms' : '-'}');
      lines.add('流量: ↑${info.bytesSent} ↓${info.bytesReceived}');
      lines.add('状态: ${info.transportState}');
      lines.add(
        '候选对: ${info.candidatePairCount} selected=${info.fromSelectedPair}',
      );
      lines.add('本地候选: ${info.localCandidateTypes}');
      lines.add('远端候选: ${info.remoteCandidateTypes}');
      lines.add('采集时间: ${_formatTime(info.at)}');
    }
    lines.add('--- NAT ---');
    lines.add(
      'Agent NAT: ${connection.natType} ${connection.natReport?.describe() ?? '-'}',
    );
    lines.add('本机 STUN: ${_localNat?.describe() ?? '-'}');
    lines.add('信令 TCP: ${_tcp == null ? '-' : '${_tcp!.endpoint} ${_tcp!.label}'}');
    lines.add('--- 省流策略 ---');
    lines.add('策略: ${policy?.describe() ?? '-'}');
    final status = _transcodeStatus;
    if (status != null) {
      lines.add(
        '转码: enabled=${status.enabled} available=${status.available} '
        'cached=${status.cachedCount}/${_formatBytes(status.cachedBytes)} '
        'max=${_formatBytes(status.maxBytes)} inflight=${status.inflight}',
      );
      for (final p in status.profiles) {
        lines.add(
          '档位: ${p.name} ext=${p.ext} type=${p.contentType} '
          'bitrate=${p.bitrateKbps}kbps',
        );
      }
    } else {
      lines.add('转码: 未知');
    }
    return lines.join('\n');
  }

  static String _statusLabel(ConnectionManager connection) {
    switch (connection.status) {
      case LinkStatus.connected:
        if (connection.mode == LinkMode.relay) return '已连接（中继）';
        if (connection.mode == LinkMode.direct) return '已连接（P2P 直连）';
        return '已连接';
      case LinkStatus.connecting:
        return '连接中…';
      case LinkStatus.reconnecting:
        return '重连中…';
      case LinkStatus.failed:
        return '连接失败';
      case LinkStatus.idle:
        return '未连接';
    }
  }

  static String _endpointText(String type, String proto, String addr) {
    final t = type.isEmpty ? '?' : type;
    final p = proto.isEmpty ? '' : '/$proto';
    final a = addr.isEmpty ? '' : ' $addr';
    return '$t$p$a';
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    if (unit == 0) return '${value.toStringAsFixed(0)} B';
    final text =
        value >= 100 ? value.toStringAsFixed(0) : value.toStringAsFixed(1);
    return '$text ${units[unit]}';
  }

  static String _formatTime(int ms) {
    if (ms <= 0) return '—';
    final t = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  static String _hostOf(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.host.isEmpty) return raw;
    return uri.port > 0 ? '${uri.host}:${uri.port}' : uri.host;
  }
}
