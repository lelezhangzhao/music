import 'dart:async';
import 'dart:convert';

import 'package:flutter_webrtc/flutter_webrtc.dart';

/// 公共 STUN 服务器：本机 NAT 探测默认使用（不含任何 TURN 凭证）。
const List<String> defaultStunUrls = <String>[
  'stun:stun.qq.com:3478',
  'stun:stun.l.google.com:19302',
];

/// 统计报告的最小抽象：便于把 WebRTC getStats 结果交给纯函数做解析与单测。
class StatsEntry {
  const StatsEntry({
    required this.id,
    required this.type,
    required this.values,
  });

  final String id;
  final String type;
  final Map<String, dynamic> values;
}

/// NAT 类型（与 Agent 侧 NAT 探测结论一致）。
enum NatKind { unknown, cone, symmetric, blocked }

/// 一次 NAT 诊断结论（可来自 Agent 上报或本机 STUN 探测）。
class NatReport {
  const NatReport({
    this.kind = NatKind.unknown,
    this.stunReachable = false,
    this.udpLikelyBlocked = false,
    this.mappedPortSpread = 0,
    this.source = '',
    this.error = '',
  });

  final NatKind kind;
  final bool stunReachable;
  final bool udpLikelyBlocked;

  /// STUN 返回的映射端口数量：1 为锥形，>1 为对称 NAT。
  final int mappedPortSpread;

  /// 结论来源：`agent`（Agent 心跳上报）或 `local`（本机 STUN 探测）。
  final String source;
  final String error;

  String get shortLabel {
    switch (kind) {
      case NatKind.cone:
        return '锥形';
      case NatKind.symmetric:
        return '对称';
      case NatKind.blocked:
        return '受限';
      case NatKind.unknown:
        return '未知';
    }
  }

  String get label {
    switch (kind) {
      case NatKind.cone:
        return '锥形 NAT（可打洞）';
      case NatKind.symmetric:
        return '对称 NAT（打洞困难，多走中继）';
      case NatKind.blocked:
        return 'UDP 受限 / STUN 不可达';
      case NatKind.unknown:
        return '未知';
    }
  }

  factory NatReport.fromAgentNatType(String raw) {
    final value = raw.trim().toLowerCase();
    switch (value) {
      case 'cone':
        return const NatReport(
          kind: NatKind.cone,
          stunReachable: true,
          mappedPortSpread: 1,
          source: 'agent',
        );
      case 'symmetric':
        return const NatReport(
          kind: NatKind.symmetric,
          stunReachable: true,
          mappedPortSpread: 2,
          source: 'agent',
        );
      case 'blocked':
        return const NatReport(
          kind: NatKind.blocked,
          udpLikelyBlocked: true,
          source: 'agent',
        );
      default:
        return const NatReport();
    }
  }

  /// 按本机 STUN 收集到的 `typ srflx` 端口集合判断 NAT 类型。
  factory NatReport.fromSrflxPorts(Set<int> ports) {
    if (ports.isEmpty) {
      return const NatReport(
        kind: NatKind.blocked,
        udpLikelyBlocked: true,
        source: 'local',
      );
    }
    return NatReport(
      kind: ports.length > 1 ? NatKind.symmetric : NatKind.cone,
      stunReachable: true,
      mappedPortSpread: ports.length,
      source: 'local',
    );
  }

  String describe() {
    final buffer = StringBuffer(label);
    if (mappedPortSpread > 0) {
      buffer.write(' · 映射端口 $mappedPortSpread 个');
    }
    if (error.isNotEmpty) {
      buffer.write(' · $error');
    }
    return buffer.toString();
  }
}

/// 当前选中候选对的链路与流量快照（诊断面板展示 + 模式检测依据）。
class LinkInfo {
  const LinkInfo({
    this.localType = '',
    this.remoteType = '',
    this.localProto = '',
    this.remoteProto = '',
    this.localAddrMasked = '',
    this.remoteAddrMasked = '',
    this.rttMs = -1,
    this.bytesSent = 0,
    this.bytesReceived = 0,
    this.fromSelectedPair = false,
    this.transportState = '',
    this.candidatePairCount = 0,
    this.localCandidateTypes = '',
    this.remoteCandidateTypes = '',
    this.at = 0,
  });

  final String localType;
  final String remoteType;
  final String localProto;
  final String remoteProto;
  final String localAddrMasked;
  final String remoteAddrMasked;
  final int rttMs;
  final int bytesSent;
  final int bytesReceived;
  final bool fromSelectedPair;
  final String transportState;
  final int candidatePairCount;
  final String localCandidateTypes;
  final String remoteCandidateTypes;
  final int at;

  bool get hasPair => localType.isNotEmpty || remoteType.isNotEmpty;

  /// 任一端为 relay 候选即视为中继链路。
  bool get isRelay => localType == 'relay' || remoteType == 'relay';

  String get modeLabel {
    if (!hasPair) return '未知';
    return isRelay ? '中继' : 'P2P 直连';
  }

  String describe() {
    final local = _endpoint(localType, localProto, localAddrMasked);
    final remote = _endpoint(remoteType, remoteProto, remoteAddrMasked);
    final parts = <String>[
      '$local <-> $remote',
      if (rttMs >= 0) 'RTT ${rttMs}ms',
      '↑$bytesSent ↓$bytesReceived',
      if (fromSelectedPair) 'selected pair',
    ];
    return parts.join(' · ');
  }

  static String _endpoint(String type, String proto, String addr) {
    final t = type.isEmpty ? '?' : type;
    final p = proto.isEmpty ? '' : '/$proto';
    final a = addr.isEmpty ? '' : ' $addr';
    return '$t$p$a';
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'local_type': localType,
        'remote_type': remoteType,
        'local_proto': localProto,
        'remote_proto': remoteProto,
        'local_addr_masked': localAddrMasked,
        'remote_addr_masked': remoteAddrMasked,
        'rtt_ms': rttMs,
        'bytes_sent': bytesSent,
        'bytes_received': bytesReceived,
        'from_selected_pair': fromSelectedPair,
        'transport_state': transportState,
        'candidate_pair_count': candidatePairCount,
        'local_candidate_types': localCandidateTypes,
        'remote_candidate_types': remoteCandidateTypes,
        'at': at,
      };
}

/// 脱敏 IP 地址：IPv4 保留前两段，IPv6 保留前两组，mDNS 主机名保持原样。
String maskAddress(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return '';
  if (value.endsWith('.local')) return value;
  final ipv4 =
      RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(value);
  if (ipv4 != null) return '${ipv4.group(1)}.${ipv4.group(2)}.x.x';
  if (value.contains(':')) {
    final groups = value.split(':').where((g) => g.isNotEmpty).toList();
    if (groups.length >= 2) return '${groups[0]}:${groups[1]}:x:x';
    if (groups.length == 1) return '${groups[0]}:x:x';
  }
  if (value.length <= 4) return '***';
  return '${value.substring(0, 2)}***';
}

/// 从 SDP 中提取 `typ srflx` 候选的端口集合（与 Agent 侧 NAT 探测算法一致）。
Set<int> parseSrflxPorts(String sdp) {
  final ports = <int>{};
  for (final line in const LineSplitter().convert(sdp)) {
    if (!line.startsWith('a=candidate:')) continue;
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length < 8) continue;
    final typIndex = parts.indexOf('typ');
    if (typIndex < 0 || typIndex + 1 >= parts.length) continue;
    if (parts[typIndex + 1] != 'srflx') continue;
    final port = int.tryParse(parts[5]);
    if (port != null && port > 0) ports.add(port);
  }
  return ports;
}

/// 统计某一侧（`local` / `remote`）各类候选数量，格式如 `host=2,srflx=1`。
String candidateTypeSummaryOf(List<StatsEntry> entries, String side) {
  final targetType = '$side-candidate';
  final counts = <String, int>{};
  for (final entry in entries) {
    if (entry.type != targetType) continue;
    final type = (entry.values['candidateType'] ?? '').toString().trim();
    if (type.isEmpty) continue;
    counts[type] = (counts[type] ?? 0) + 1;
  }
  if (counts.isEmpty) return '';
  const order = <String>['host', 'srflx', 'prflx', 'relay'];
  final keys = counts.keys.toList()
    ..sort((a, b) {
      final ia = order.indexOf(a);
      final ib = order.indexOf(b);
      if (ia >= 0 && ib >= 0) return ia.compareTo(ib);
      if (ia >= 0) return -1;
      if (ib >= 0) return 1;
      return a.compareTo(b);
    });
  return keys.map((k) => '$k=${counts[k]}').join(',');
}

int _numToInt(dynamic raw) {
  if (raw is num) return raw.toInt();
  if (raw is String) {
    final parsed = num.tryParse(raw);
    if (parsed != null) return parsed.toInt();
  }
  return 0;
}

double _numToDouble(dynamic raw) {
  if (raw is num) return raw.toDouble();
  if (raw is String) {
    return double.tryParse(raw) ?? 0;
  }
  return 0;
}

int _pairBytes(StatsEntry pair) =>
    _numToInt(pair.values['bytesSent']) + _numToInt(pair.values['bytesReceived']);

/// 从 WebRTC stats 报告中解析当前选中的候选对与候选统计。
///
/// 优先使用 transport 的 `selectedCandidatePairId`；缺失时回退到
/// `nominated + succeeded` 且收发字节最多的候选对。
LinkInfo? parseLinkStats(List<StatsEntry> entries, {int? nowMs}) {
  final pairEntries = <StatsEntry>[];
  final candidates = <String, StatsEntry>{};
  StatsEntry? transport;
  for (final entry in entries) {
    switch (entry.type) {
      case 'candidate-pair':
        pairEntries.add(entry);
        break;
      case 'local-candidate':
      case 'remote-candidate':
      case 'candidate':
        candidates[entry.id] = entry;
        break;
      case 'transport':
        transport ??= entry;
        break;
      default:
        break;
    }
  }
  if (pairEntries.isEmpty) return null;

  StatsEntry? selected;
  var fromSelected = false;
  final selectedId =
      (transport?.values['selectedCandidatePairId'] ?? '').toString();
  if (selectedId.isNotEmpty) {
    for (final pair in pairEntries) {
      if (pair.id == selectedId) {
        selected = pair;
        fromSelected = true;
        break;
      }
    }
  }
  if (selected == null) {
    var pool = pairEntries
        .where((p) =>
            p.values['nominated'] == true &&
            (p.values['state'] == null || p.values['state'] == 'succeeded'))
        .toList();
    if (pool.isEmpty) {
      pool = pairEntries.where((p) => p.values['nominated'] == true).toList();
    }
    if (pool.isEmpty) {
      pool = pairEntries.where((p) => p.values['state'] == 'succeeded').toList();
    }
    if (pool.isNotEmpty) {
      pool.sort((a, b) => _pairBytes(b).compareTo(_pairBytes(a)));
      selected = pool.first;
    }
  }
  if (selected == null) return null;

  final localId = (selected.values['localCandidateId'] ?? '').toString();
  final remoteId = (selected.values['remoteCandidateId'] ?? '').toString();
  final localCand = candidates[localId];
  final remoteCand = candidates[remoteId];

  String valueOf(StatsEntry? entry, String key) =>
      entry == null ? '' : (entry.values[key] ?? '').toString();

  String endpointAddr(StatsEntry? entry) {
    if (entry == null) return '';
    final addr =
        (entry.values['address'] ?? entry.values['ip'] ?? '').toString();
    final masked = maskAddress(addr);
    if (masked.isEmpty) return '';
    final port = valueOf(entry, 'port');
    return port.isEmpty ? masked : '$masked:$port';
  }

  final rttRaw = selected.values['currentRoundTripTime'];
  var rttMs = -1;
  if (rttRaw != null) {
    final seconds = _numToDouble(rttRaw);
    if (seconds > 0) rttMs = (seconds * 1000).round();
  }

  final stateParts = <String>[];
  final iceState = valueOf(transport, 'iceState');
  final dtlsState = valueOf(transport, 'dtlsState');
  final pairState = valueOf(selected, 'state');
  if (iceState.isNotEmpty) stateParts.add('ice=$iceState');
  if (dtlsState.isNotEmpty) stateParts.add('dtls=$dtlsState');
  if (stateParts.isEmpty && pairState.isNotEmpty) {
    stateParts.add('pair=$pairState');
  }

  return LinkInfo(
    localType: valueOf(localCand, 'candidateType'),
    remoteType: valueOf(remoteCand, 'candidateType'),
    localProto: valueOf(localCand, 'protocol'),
    remoteProto: valueOf(remoteCand, 'protocol'),
    localAddrMasked: endpointAddr(localCand),
    remoteAddrMasked: endpointAddr(remoteCand),
    rttMs: rttMs,
    bytesSent: _numToInt(selected.values['bytesSent']),
    bytesReceived: _numToInt(selected.values['bytesReceived']),
    fromSelectedPair: fromSelected,
    transportState: stateParts.join(' '),
    candidatePairCount: pairEntries.length,
    localCandidateTypes: candidateTypeSummaryOf(entries, 'local'),
    remoteCandidateTypes: candidateTypeSummaryOf(entries, 'remote'),
    at: nowMs ?? DateTime.now().millisecondsSinceEpoch,
  );
}

Map<String, dynamic> _normalizeStatsValues(Map<dynamic, dynamic> raw) {
  final out = <String, dynamic>{};
  raw.forEach((key, value) {
    out[key.toString()] = value;
  });
  return out;
}

/// 读取当前 PeerConnection 的选路与流量诊断信息；失败返回 null。
Future<LinkInfo?> inspectPeerConnectionLink(
  RTCPeerConnection? pc, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  if (pc == null) return null;
  try {
    final stats = await pc.getStats().timeout(timeout);
    final entries = <StatsEntry>[
      for (final report in stats)
        StatsEntry(
          id: report.id,
          type: report.type,
          values: _normalizeStatsValues(report.values),
        ),
    ];
    return parseLinkStats(entries);
  } catch (_) {
    return null;
  }
}

/// 过滤出可用的 STUN URL（丢弃 turn/turns 等带凭证的条目）。
List<String> stunUrlsOf(List<String> urls) {
  final out = <String>[];
  final seen = <String>{};
  for (final raw in urls) {
    final value = raw.trim();
    if (value.isEmpty) continue;
    if (!value.toLowerCase().startsWith('stun:')) continue;
    if (seen.add(value.toLowerCase())) out.add(value);
  }
  return out;
}

/// 本机 STUN-only NAT 探测：临时 PeerConnection 收集 `typ srflx` 端口，
/// 映射端口唯一为锥形 NAT，不唯一为对称 NAT，没有则 UDP 受限。
Future<NatReport> probeNat(
  List<String> stunUrls, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final urls = stunUrlsOf(stunUrls);
  if (urls.isEmpty) return const NatReport();
  RTCPeerConnection? pc;
  try {
    pc = await createPeerConnection(<String, dynamic>{
      'iceServers': [
        <String, dynamic>{'urls': urls},
      ],
      'sdpSemantics': 'unified-plan',
    });
    final dcInit = RTCDataChannelInit()..ordered = true;
    await pc.createDataChannel('nat-probe', dcInit);
    final offer = await pc.createOffer(<String, dynamic>{});
    await pc.setLocalDescription(offer);
    final deadline = DateTime.now().add(timeout);
    var sdp = '';
    int? firstSrflxAtMs;
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      try {
        final desc = await pc.getLocalDescription();
        final sdpText = desc?.sdp;
        if (sdpText != null && sdpText.isNotEmpty) sdp = sdpText;
      } catch (_) {}
      final ports = parseSrflxPorts(sdp);
      final now = DateTime.now().millisecondsSinceEpoch;
      if (ports.isNotEmpty) {
        firstSrflxAtMs ??= now;
        // 首个 srflx 出现后多等 1.2s，让其它 STUN 服务器也返回映射端口，
        // 以便区分锥形 NAT 与对称 NAT（同一本地端口映射到不同外部端口）。
        if (now - firstSrflxAtMs >= 1200) break;
      }
      if (pc.iceGatheringState ==
          RTCIceGatheringState.RTCIceGatheringStateComplete) {
        break;
      }
    }
    if (sdp.trim().isEmpty) {
      return const NatReport(error: '未获取到本地 SDP');
    }
    return NatReport.fromSrflxPorts(parseSrflxPorts(sdp));
  } catch (e) {
    return NatReport(kind: NatKind.unknown, error: e.toString());
  } finally {
    if (pc != null) {
      try {
        await pc.close();
      } catch (_) {}
      try {
        await pc.dispose();
      } catch (_) {}
    }
  }
}
