export 'stream_proxy_base.dart';
export 'stream_proxy_stub.dart'
    if (dart.library.io) 'stream_proxy_io.dart'
    if (dart.library.js_interop) 'stream_proxy_web.dart';
