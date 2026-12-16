import '../services/tunnel_client.dart';
import 'stream_proxy_base.dart';

StreamProxy createStreamProxy() => _UnsupportedStreamProxy();

class _UnsupportedStreamProxy implements StreamProxy {
  @override
  Future<void> start(Future<TunnelClient?> Function() tunnelProvider) {
    throw UnsupportedError('当前平台不支持流代理');
  }

  @override
  String streamUrl(String trackId) => '/stream/$trackId';

  @override
  Future<void> stop() async {}
}
