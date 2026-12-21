import '../cache/audio_cache.dart';
import '../services/transcode_client.dart';
import '../services/tunnel_client.dart';
import 'stream_policy.dart';
import 'stream_proxy_base.dart';

StreamProxy createStreamProxy({
  AudioCache? cache,
  StreamPolicy? policy,
  TranscodeClient? transcode,
}) =>
    _UnsupportedStreamProxy();

class _UnsupportedStreamProxy implements StreamProxy {
  @override
  Future<void> start(Future<TunnelClient?> Function() tunnelProvider) {
    throw UnsupportedError('当前平台不支持流代理');
  }

  @override
  String streamUrl(String trackId, {String? quality}) =>
      '/stream/$trackId${quality == 'low' ? '.low' : ''}';

  @override
  String lowStreamUrl(String trackId) => streamUrl(trackId, quality: 'low');

  @override
  String get baseUrl => '';

  @override
  void setUpstreamNotFoundListener(void Function(String trackId)? listener) {}

  @override
  Future<void> stop() async {}
}
