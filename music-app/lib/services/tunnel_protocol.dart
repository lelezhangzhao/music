import 'dart:typed_data';

/// DataChannel 隧道二进制帧编解码，与 music-agent/internal/tunnel/protocol.go 保持一致：
///   [stream_id uint32 大端][frame_type byte=0x01][payload]
/// 文本消息（JSON）走 DataChannel 的 string 消息，不在此处编码。
class TunnelProtocol {
  TunnelProtocol._();

  static const int frameData = 0x01;
  static const int maxChunk = 16 * 1024;
  static const int headerSize = 5;

  static Uint8List encodeData(int stream, Uint8List payload) {
    final out = Uint8List(headerSize + payload.length);
    final view = ByteData.sublistView(out);
    view.setUint32(0, stream, Endian.big);
    out[4] = frameData;
    out.setRange(headerSize, out.length, payload);
    return out;
  }

  static DecodedFrame? decode(Uint8List data) {
    if (data.length < headerSize) return null;
    final view = ByteData.sublistView(data);
    final stream = view.getUint32(0, Endian.big);
    final type = data[4];
    final payload = Uint8List.sublistView(data, headerSize);
    return DecodedFrame(stream: stream, type: type, payload: payload);
  }
}

class DecodedFrame {
  const DecodedFrame({
    required this.stream,
    required this.type,
    required this.payload,
  });

  final int stream;
  final int type;
  final Uint8List payload;
}
