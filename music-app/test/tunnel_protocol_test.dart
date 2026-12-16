import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/services/tunnel_protocol.dart';

void main() {
  test('数据帧编码与解码保持与 music-agent 协议一致', () {
    final payload = Uint8List.fromList(List<int>.generate(100, (i) => i % 256));
    final encoded = TunnelProtocol.encodeData(0x01020304, payload);
    expect(encoded.length, TunnelProtocol.headerSize + payload.length);
    expect(encoded.sublist(0, 4), [0x01, 0x02, 0x03, 0x04]);
    expect(encoded[4], TunnelProtocol.frameData);

    final frame = TunnelProtocol.decode(encoded);
    expect(frame, isNotNull);
    expect(frame!.stream, 0x01020304);
    expect(frame.type, TunnelProtocol.frameData);
    expect(frame.payload, payload);
  });

  test('过短的帧会被拒绝', () {
    expect(TunnelProtocol.decode(Uint8List(0)), isNull);
    expect(TunnelProtocol.decode(Uint8List(4)), isNull);
  });

  test('空载荷帧可以正常解码', () {
    final encoded = TunnelProtocol.encodeData(7, Uint8List(0));
    final frame = TunnelProtocol.decode(encoded);
    expect(frame, isNotNull);
    expect(frame!.stream, 7);
    expect(frame.payload.isEmpty, isTrue);
  });

  test('最大分块大小与 agent 一致（16KB）', () {
    expect(TunnelProtocol.maxChunk, 16 * 1024);
  });
}
