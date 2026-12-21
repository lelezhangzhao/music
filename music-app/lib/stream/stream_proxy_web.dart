import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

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
    WebStreamProxy();

@JS('__musicStreamHead')
external void _jsStreamHead(JSString reqId, JSNumber status, JSString headersJson);

@JS('__musicStreamChunk')
external void _jsStreamChunk(JSString reqId, JSUint8Array data);

@JS('__musicStreamEnd')
external void _jsStreamEnd(JSString reqId);

@JS('__musicStreamError')
external void _jsStreamError(JSString reqId, JSString message);

class _WebActive {
  _WebActive();

  TunnelResponse? response;
  int credits = 0;
  Completer<void>? creditWaiter;
  bool cancelled = false;

  void grant(int count) {
    credits += count;
    final waiter = creditWaiter;
    creditWaiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  void cancel() {
    cancelled = true;
    final waiter = creditWaiter;
    creditWaiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
    response?.cancel();
  }
}

/// Web 端流代理：
/// Service Worker（stream_sw.js）拦截 `/stream/{id}` 请求，经 postMessage
/// 通知页面；页面通过 DataChannel 隧道拉取数据并按拉取信用窗口回传。
class WebStreamProxy implements StreamProxy {
  Future<TunnelClient?> Function()? _tunnelProvider;
  final Map<String, _WebActive> _active = <String, _WebActive>{};
  bool _handlersInstalled = false;

  @override
  Future<void> start(Future<TunnelClient?> Function() tunnelProvider) async {
    _tunnelProvider = tunnelProvider;
    _installHandlers();
    try {
      final container = web.window.navigator.serviceWorker;
      await container.register('/stream_sw.js'.toJS).toDart;
      await container.ready.toDart;
      var tries = 0;
      while (container.controller == null && tries < 100) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        tries++;
      }
      if (container.controller == null) {
        throw Exception('Service Worker 尚未接管页面，请刷新后重试');
      }
    } catch (e) {
      throw Exception('Service Worker 注册失败（Web 端需要 HTTPS 或 localhost）: $e');
    }
  }

  @override
  String streamUrl(String trackId, {String? quality}) {
    // Service Worker 按 pathname 解析 /stream/{id}，不能用 query 携带质量参数；
    // Web 端不走中继省流转码，统一返回原路径。
    return '/stream/${Uri.encodeComponent(trackId)}';
  }

  @override
  String lowStreamUrl(String trackId) => streamUrl(trackId, quality: 'low');

  @override
  String get baseUrl => '';

  @override
  void setUpstreamNotFoundListener(void Function(String trackId)? listener) {}

  @override
  Future<void> stop() async {
    _tunnelProvider = null;
    final active = _active.values.toList();
    _active.clear();
    for (final item in active) {
      item.cancel();
    }
  }

  void _installHandlers() {
    if (_handlersInstalled) return;
    final context = globalContext;
    context.setProperty('__musicDartOpen'.toJS, _onJsOpen.toJS);
    context.setProperty('__musicDartPull'.toJS, _onJsPull.toJS);
    context.setProperty('__musicDartCancel'.toJS, _onJsCancel.toJS);
    _handlersInstalled = true;
  }

  void _onJsOpen(
    JSString reqIdJs,
    JSString idJs,
    JSString methodJs,
    JSString headersJsonJs,
  ) {
    final reqId = reqIdJs.toDart;
    final id = idJs.toDart;
    final method = methodJs.toDart;
    final headers = <String, String>{};
    try {
      final decoded = jsonDecode(headersJsonJs.toDart);
      if (decoded is Map) {
        decoded.forEach((key, value) {
          headers[key.toString()] = value.toString();
        });
      }
    } catch (_) {}

    final active = _WebActive();
    _active[reqId] = active;
    final provider = _tunnelProvider;

    unawaited(() async {
      try {
        TunnelResponse response;
        try {
          TunnelClient? tunnel;
          if (provider != null) {
            try {
              tunnel = await provider();
            } catch (_) {
              tunnel = null;
            }
          }
          if (active.cancelled) return;
          if (tunnel == null) {
            throw TunnelException('本地代理未连接');
          }
          response = await tunnel.request(
            method,
            '/stream/$id',
            headers: headers.isEmpty ? null : headers,
          );
        } catch (e) {
          if (!active.cancelled) {
            _jsStreamError(reqId.toJS, e.toString().toJS);
          }
          return;
        }

        if (active.cancelled) {
          response.cancel();
          return;
        }
        active.response = response;
        _jsStreamHead(
          reqId.toJS,
          response.status.toJS,
          jsonEncode(response.headers).toJS,
        );

        try {
          await for (final Uint8List chunk in response.body) {
            if (active.cancelled) break;
            while (active.credits <= 0 && !active.cancelled) {
              active.creditWaiter = Completer<void>();
              await active.creditWaiter!.future;
            }
            if (active.cancelled) break;
            active.credits--;
            _jsStreamChunk(reqId.toJS, chunk.toJS);
          }
          if (active.cancelled) {
            response.cancel();
          } else {
            _jsStreamEnd(reqId.toJS);
          }
        } catch (e) {
          if (active.cancelled) {
            response.cancel();
          } else {
            _jsStreamError(reqId.toJS, e.toString().toJS);
          }
        }
      } finally {
        _active.remove(reqId);
      }
    }());
  }

  void _onJsPull(JSString reqIdJs) {
    final active = _active[reqIdJs.toDart];
    if (active == null || active.cancelled) return;
    // 每次 pull 预取 4 个分块（64KB），由 Service Worker 的 HWM 自然限流。
    active.grant(4);
  }

  void _onJsCancel(JSString reqIdJs) {
    final active = _active.remove(reqIdJs.toDart);
    active?.cancel();
  }
}
