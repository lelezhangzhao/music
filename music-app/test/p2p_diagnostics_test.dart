import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/services/p2p_diagnostics.dart';

void main() {
  group('NAT 诊断', () {
    test('Agent nat_type 字符串映射', () {
      final cone = NatReport.fromAgentNatType(' Cone ');
      expect(cone.kind, NatKind.cone);
      expect(cone.stunReachable, isTrue);
      expect(cone.mappedPortSpread, 1);
      expect(cone.source, 'agent');
      expect(cone.shortLabel, '锥形');

      final symmetric = NatReport.fromAgentNatType('symmetric');
      expect(symmetric.kind, NatKind.symmetric);
      expect(symmetric.mappedPortSpread, 2);
      expect(symmetric.shortLabel, '对称');

      final blocked = NatReport.fromAgentNatType('blocked');
      expect(blocked.kind, NatKind.blocked);
      expect(blocked.udpLikelyBlocked, isTrue);
      expect(blocked.shortLabel, '受限');

      final unknown = NatReport.fromAgentNatType('');
      expect(unknown.kind, NatKind.unknown);
      expect(unknown.shortLabel, '未知');
    });

    test('本机 srflx 映射端口判断锥形/对称/受限', () {
      final blocked = NatReport.fromSrflxPorts(<int>{});
      expect(blocked.kind, NatKind.blocked);
      expect(blocked.udpLikelyBlocked, isTrue);
      expect(blocked.source, 'local');

      final cone = NatReport.fromSrflxPorts(<int>{50000});
      expect(cone.kind, NatKind.cone);
      expect(cone.stunReachable, isTrue);
      expect(cone.mappedPortSpread, 1);
      expect(cone.describe(), contains('映射端口 1 个'));

      final symmetric = NatReport.fromSrflxPorts(<int>{50000, 50001});
      expect(symmetric.kind, NatKind.symmetric);
      expect(symmetric.mappedPortSpread, 2);
      expect(symmetric.label, contains('对称 NAT'));
    });

    test('stunUrlsOf 过滤非 stun 协议并去重', () {
      expect(
        stunUrlsOf(<String>[
          'stun:stun.qq.com:3478',
          ' turn:turn.example.com:3478',
          'STUN:stun.qq.com:3478',
          '',
          'stun:stun.l.google.com:19302',
        ]),
        <String>['stun:stun.qq.com:3478', 'stun:stun.l.google.com:19302'],
      );
    });
  });

  group('地址脱敏与 SDP 解析', () {
    test('maskAddress 脱敏 IPv4 / IPv6 / mDNS / 普通字符串', () {
      expect(maskAddress('192.168.1.100'), '192.168.x.x');
      expect(maskAddress('10.0.0.1'), '10.0.x.x');
      expect(maskAddress('2001:db8:85a3::8a2e'), '2001:db8:x:x');
      expect(maskAddress('abcd.local'), 'abcd.local');
      expect(maskAddress(''), '');
      expect(maskAddress('abcdef'), 'ab***');
      expect(maskAddress('abc'), '***');
    });

    test('parseSrflxPorts 仅提取 srflx 候选端口', () {
      const sdp = '''
v=0
a=candidate:1 1 udp 2122260223 192.168.1.2 50000 typ host generation 0
a=candidate:2 1 udp 1694498815 203.0.113.5 54321 typ srflx raddr 192.168.1.2 rport 50000
a=candidate:3 1 udp 1694498815 203.0.113.5 54322 typ srflx raddr 192.168.1.2 rport 50000
a=candidate:4 1 udp 16777215 198.51.100.7 3478 typ relay raddr 203.0.113.5 rport 54321
''';
      expect(parseSrflxPorts(sdp), <int>{54321, 54322});
      expect(parseSrflxPorts(''), isEmpty);
    });

    test('candidateTypeSummaryOf 按固定顺序统计', () {
      final entries = <StatsEntry>[
        const StatsEntry(
          id: 'l1',
          type: 'local-candidate',
          values: <String, dynamic>{'candidateType': 'host'},
        ),
        const StatsEntry(
          id: 'l2',
          type: 'local-candidate',
          values: <String, dynamic>{'candidateType': 'srflx'},
        ),
        const StatsEntry(
          id: 'l3',
          type: 'local-candidate',
          values: <String, dynamic>{'candidateType': 'host'},
        ),
        const StatsEntry(
          id: 'l4',
          type: 'local-candidate',
          values: <String, dynamic>{'candidateType': 'relay'},
        ),
        const StatsEntry(
          id: 'r1',
          type: 'remote-candidate',
          values: <String, dynamic>{'candidateType': 'srflx'},
        ),
      ];
      expect(candidateTypeSummaryOf(entries, 'local'), 'host=2,srflx=1,relay=1');
      expect(candidateTypeSummaryOf(entries, 'remote'), 'srflx=1');
      expect(candidateTypeSummaryOf(entries, 'other'), '');
    });
  });

  group('WebRTC 统计解析', () {
    test('优先使用 transport selectedCandidatePairId 识别中继链路', () {
      final entries = <StatsEntry>[
        const StatsEntry(
          id: 't1',
          type: 'transport',
          values: <String, dynamic>{
            'selectedCandidatePairId': 'p1',
            'iceState': 'connected',
            'dtlsState': 'connected',
          },
        ),
        const StatsEntry(
          id: 'p1',
          type: 'candidate-pair',
          values: <String, dynamic>{
            'localCandidateId': 'l1',
            'remoteCandidateId': 'r1',
            'state': 'succeeded',
            'nominated': true,
            'bytesSent': 1000,
            'bytesReceived': 2000,
            'currentRoundTripTime': 0.032,
          },
        ),
        const StatsEntry(
          id: 'p2',
          type: 'candidate-pair',
          values: <String, dynamic>{
            'localCandidateId': 'l1',
            'remoteCandidateId': 'r2',
            'state': 'succeeded',
            'bytesSent': 0,
            'bytesReceived': 0,
          },
        ),
        const StatsEntry(
          id: 'l1',
          type: 'local-candidate',
          values: <String, dynamic>{
            'candidateType': 'host',
            'protocol': 'udp',
            'address': '192.168.1.2',
            'port': 50000,
          },
        ),
        const StatsEntry(
          id: 'r1',
          type: 'remote-candidate',
          values: <String, dynamic>{
            'candidateType': 'relay',
            'protocol': 'udp',
            'address': '203.0.113.5',
            'port': 3478,
          },
        ),
        const StatsEntry(
          id: 'r2',
          type: 'remote-candidate',
          values: <String, dynamic>{
            'candidateType': 'host',
            'protocol': 'udp',
            'address': '198.51.100.9',
            'port': 40000,
          },
        ),
      ];
      final info = parseLinkStats(entries, nowMs: 12345)!;
      expect(info.fromSelectedPair, isTrue);
      expect(info.localType, 'host');
      expect(info.remoteType, 'relay');
      expect(info.isRelay, isTrue);
      expect(info.modeLabel, '中继');
      expect(info.rttMs, 32);
      expect(info.bytesSent, 1000);
      expect(info.bytesReceived, 2000);
      expect(info.localAddrMasked, '192.168.x.x:50000');
      expect(info.remoteAddrMasked, '203.0.x.x:3478');
      expect(info.transportState, 'ice=connected dtls=connected');
      expect(info.candidatePairCount, 2);
      expect(info.localCandidateTypes, 'host=1');
      expect(info.remoteCandidateTypes, 'host=1,relay=1');
      expect(info.at, 12345);
    });

    test('无 selectedCandidatePairId 时回退到 nominated 且流量最大的候选对', () {
      final entries = <StatsEntry>[
        const StatsEntry(
          id: 'p1',
          type: 'candidate-pair',
          values: <String, dynamic>{
            'localCandidateId': 'l1',
            'remoteCandidateId': 'r1',
            'state': 'succeeded',
            'nominated': true,
            'bytesSent': 10,
            'bytesReceived': 20,
            'currentRoundTripTime': 0.02,
          },
        ),
        const StatsEntry(
          id: 'p2',
          type: 'candidate-pair',
          values: <String, dynamic>{
            'localCandidateId': 'l1',
            'remoteCandidateId': 'r2',
            'state': 'succeeded',
            'nominated': true,
            'bytesSent': 500,
            'bytesReceived': 600,
            'currentRoundTripTime': 0.05,
          },
        ),
        const StatsEntry(
          id: 'l1',
          type: 'local-candidate',
          values: <String, dynamic>{
            'candidateType': 'host',
            'protocol': 'udp',
            'address': '192.168.1.2',
          },
        ),
        const StatsEntry(
          id: 'r1',
          type: 'remote-candidate',
          values: <String, dynamic>{
            'candidateType': 'relay',
            'protocol': 'udp',
            'address': '203.0.113.5',
          },
        ),
        const StatsEntry(
          id: 'r2',
          type: 'remote-candidate',
          values: <String, dynamic>{
            'candidateType': 'srflx',
            'protocol': 'udp',
            'address': '198.51.100.9',
          },
        ),
      ];
      final info = parseLinkStats(entries, nowMs: 1)!;
      expect(info.fromSelectedPair, isFalse);
      expect(info.remoteType, 'srflx');
      expect(info.isRelay, isFalse);
      expect(info.modeLabel, 'P2P 直连');
      expect(info.rttMs, 50);
      expect(info.bytesSent, 500);
      expect(parseLinkStats(const <StatsEntry>[], nowMs: 1), isNull);
    });

    test('LinkInfo 描述与 toJson 输出', () {
      const info = LinkInfo(
        localType: 'host',
        remoteType: 'srflx',
        localProto: 'udp',
        remoteProto: 'udp',
        localAddrMasked: '192.168.x.x:5000',
        remoteAddrMasked: '198.51.x.x:6000',
        rttMs: 24,
        bytesSent: 100,
        bytesReceived: 200,
        fromSelectedPair: true,
        at: 42,
      );
      expect(info.hasPair, isTrue);
      expect(info.modeLabel, 'P2P 直连');
      expect(
        info.describe(),
        'host/udp 192.168.x.x:5000 <-> srflx/udp 198.51.x.x:6000 · '
        'RTT 24ms · ↑100 ↓200 · selected pair',
      );
      final json = info.toJson();
      expect(json['local_type'], 'host');
      expect(json['remote_type'], 'srflx');
      expect(json['rtt_ms'], 24);
      expect(json['bytes_sent'], 100);
      expect(json['from_selected_pair'], isTrue);
      expect(json['at'], 42);

      const unknown = LinkInfo();
      expect(unknown.hasPair, isFalse);
      expect(unknown.modeLabel, '未知');
    });
  });
}
