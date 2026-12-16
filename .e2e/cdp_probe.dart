import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cdp_lib.dart';

Future<String> findPageWs() async {
  final client = HttpClient();
  final req =
      await client.getUrl(Uri.parse('http://127.0.0.1:9333/json/list'));
  final resp = await req.close();
  final body = await resp.transform(utf8.decoder).join();
  final list = jsonDecode(body) as List;
  for (final item in list) {
    final map = item as Map<String, dynamic>;
    if (map['type'] == 'page') {
      client.close();
      return map['webSocketDebuggerUrl'] as String;
    }
  }
  client.close();
  throw StateError('no page target');
}

Future<void> main(List<String> args) async {
  final wsUrl = await findPageWs();
  final cdp = Cdp();
  await cdp.connect(wsUrl);

  final logs = <String>[];
  cdp.events.listen((event) {
    if (event.method == 'Runtime.consoleAPICalled') {
      final args = (event.params['args'] as List?) ?? [];
      final text = args
          .map((a) => ((a as Map)['value'] ?? (a as Map)['description'] ?? '')
              .toString())
          .join(' ');
      logs.add('[console.${event.params['type']}] $text');
    } else if (event.method == 'Runtime.exceptionThrown') {
      final details = event.params['exceptionDetails'] as Map?;
      logs.add(
          '[exception] ${details?['text']} ${details?['exception']?['description'] ?? ''}');
    } else if (event.method == 'Log.entryAdded') {
      final entry = event.params['entry'] as Map?;
      logs.add('[log.${entry?['level']}] ${entry?['source']}: ${entry?['text']}');
    } else if (event.method == 'Network.requestWillBeSent') {
      final req = event.params['request'] as Map?;
      final url = req?['url']?.toString() ?? '';
      if (url.contains('/stream/') ||
          url.contains('/api/') ||
          url.contains('/ws/')) {
        logs.add('[net.req] ${req?['method']} $url');
      }
    } else if (event.method == 'Network.responseReceived') {
      final resp = event.params['response'] as Map?;
      final url = resp?['url']?.toString() ?? '';
      if (url.contains('/stream/') ||
          url.contains('/api/') ||
          url.contains('/ws/')) {
        logs.add('[net.resp] ${resp?['status']} $url');
      }
    } else if (event.method == 'Network.loadingFailed') {
      final err = event.params;
      logs.add(
          '[net.fail] ${err['errorText']} blocked=${err['blockedReason']} type=${err['type']}');
    }
  });

  await cdp.send('Page.enable');
  await cdp.send('Runtime.enable');
  await cdp.send('Log.enable');
  await cdp.send('Network.enable');
  await cdp.send('Emulation.setDeviceMetricsOverride', {
    'width': 1280,
    'height': 800,
    'deviceScaleFactor': 1,
    'mobile': false,
  });

  final loaded = Completer<void>();
  cdp.events.listen((e) {
    if (e.method == 'Page.loadEventFired' && !loaded.isCompleted) {
      loaded.complete();
    }
  });
  await cdp.send('Page.navigate', {'url': 'http://127.0.0.1:5000/'});
  await loaded.future.timeout(const Duration(seconds: 20));
  await Future<void>.delayed(const Duration(seconds: 4));

  print('title=${await cdp.evalValue('document.title')}');
  print(
      'semanticsPlaceholder=${await cdp.evalValue('!!document.querySelector("flt-semantics-placeholder")')}');
  await cdp.evalValue(
      'document.querySelector("flt-semantics-placeholder")?.click()');
  await Future<void>.delayed(const Duration(seconds: 1));

  final dump = await cdp.evalValue('''
(() => {
  const out = [];
  document.querySelectorAll('flt-semantics').forEach(el => {
    const r = el.getBoundingClientRect();
    const label = el.getAttribute('aria-label') || '';
    const role = el.getAttribute('role') || '';
    const text = (el.textContent || '').trim();
    if (label || role || text) {
      out.push({role, label, text: text.slice(0, 100), x: Math.round(r.x), y: Math.round(r.y), w: Math.round(r.width), h: Math.round(r.height)});
    }
  });
  return JSON.stringify(out);
})()
''');
  print('--- semantics dump ---');
  final parsed = jsonDecode(dump as String) as List;
  for (final item in parsed) {
    print(item);
  }

  print('--- logs ---');
  for (final line in logs.take(60)) {
    print(line);
  }

  final shot = await cdp.send('Page.captureScreenshot', {'format': 'png'});
  final bytes = base64Decode(shot['data'] as String);
  final file = File('/home/zhangzhao/音乐/logs/probe-login.png');
  await file.writeAsBytes(bytes);
  print('screenshot=${file.path}');

  await cdp.close();
}
