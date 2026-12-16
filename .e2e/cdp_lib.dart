import 'dart:async';
import 'dart:convert';
import 'dart:io';

class CdpEvent {
  CdpEvent(this.method, this.params);
  final String method;
  final Map<String, dynamic> params;
}

class Cdp {
  WebSocket? _ws;
  int _nextId = 1;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  final _events = StreamController<CdpEvent>.broadcast();

  Stream<CdpEvent> get events => _events.stream;

  Future<void> connect(String wsUrl) async {
    final ws = await WebSocket.connect(wsUrl);
    _ws = ws;
    ws.listen((raw) {
      final msg = jsonDecode(raw as String) as Map<String, dynamic>;
      if (msg.containsKey('id')) {
        final id = msg['id'] as int;
        final completer = _pending.remove(id);
        if (completer != null) {
          if (msg['error'] != null) {
            completer.completeError(StateError('CDP error: ${msg['error']}'));
          } else {
            completer.complete(
                (msg['result'] as Map?)?.cast<String, dynamic>() ?? {});
          }
        }
      } else if (msg['method'] != null) {
        _events.add(CdpEvent(
          msg['method'] as String,
          (msg['params'] as Map?)?.cast<String, dynamic>() ?? {},
        ));
      }
    });
  }

  Future<Map<String, dynamic>> send(String method,
      [Map<String, dynamic>? params]) {
    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _ws!.add(jsonEncode({'id': id, 'method': method, 'params': params ?? {}}));
    return completer.future.timeout(const Duration(seconds: 30));
  }

  Future<Map<String, dynamic>> eval(String expression,
      {bool awaitPromise = false}) async {
    final res = await send('Runtime.evaluate', {
      'expression': expression,
      'returnByValue': true,
      'awaitPromise': awaitPromise,
    });
    if (res['exceptionDetails'] != null) {
      throw StateError('JS exception: ${res['exceptionDetails']}');
    }
    return (res['result'] as Map?)?.cast<String, dynamic>() ?? {};
  }

  Future<dynamic> evalValue(String expression,
      {bool awaitPromise = false}) async {
    final res = await eval(expression, awaitPromise: awaitPromise);
    return res['value'];
  }

  Future<void> close() async {
    await _ws?.close();
    await _events.close();
  }
}
