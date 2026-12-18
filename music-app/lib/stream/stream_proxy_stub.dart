import '../cache/audio_cache.dart';
import '../services/tunnel_client.dart';
import 'stream_proxy_base.dart';

StreamProxy createStreamProxy({AudioCache? cache}) => _UnsupportedStreamProxy();

class _UnsupportedStreamProxy implements StreamProxy {
  @override
  Future<void> start(Future<TunnelClient?> Function() tunnelProvider) {
    throw UnsupportedError('当前平台不支持流代理');
  }

  @override
  String streamUrl(String trackId) => '/stream/$trackId';

  @override
  String get baseUrl => '';

  @override
  void setUpstreamNotFoundListener(void Function(String trackId)? listener) {}

  @override
  Future<void> stop() async {}
}
