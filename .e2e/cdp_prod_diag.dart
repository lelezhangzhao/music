import 'dart:async';
import 'dart:convert';

import 'cdp_lib.dart';
import 'cdp_login_probe.dart' show findPageWs;

Future<void> main(List<String> args) async {
  final wsUrl = await findPageWs();
  final cdp = Cdp();
  await cdp.connect(wsUrl);
  final logs = <String>[];
  final sub = cdp.events.listen((e) {
    if (e.method == 'Runtime.consoleAPICalled') {
      final a = (e.params['args'] as List?) ?? [];
      logs.add('[console.${e.params['type']}] ${a.map((x) => (x as Map)['value'] ?? (x as Map)['description'] ?? '').join(' ')}');
    } else if (e.method == 'Runtime.exceptionThrown') {
      logs.add('[exception] ${jsonEncode(e.params['exceptionDetails'])}');
    } else if (e.method == 'Log.entryAdded') {
      logs.add('[log.${e.params['entry']?['level']}] ${e.params['entry']?['source']}: ${e.params['entry']?['text']} ${e.params['entry']?['url'] ?? ''}');
    } else if (e.method == 'Network.responseReceived') {
      final r = e.params['response'] as Map?;
      final url = r?['url'].toString() ?? '';
      if (r?['status'] != 200 && r?['status'] != 206 && r?['status'] != 304) {
        logs.add('[net] ${r?['status']} $url');
      }
    } else if (e.method == 'Network.loadingFailed') {
      logs.add('[net.fail] ${e.params['errorText']} ${e.params['type']}');
    }
  });

  await cdp.send('Page.enable');
  await cdp.send('Runtime.enable');
  await cdp.send('Log.enable');
  await cdp.send('Network.enable');

  final loaded = Completer<void>();
  final sub2 = cdp.events.listen((e) {
    if (e.method == 'Page.loadEventFired' && !loaded.isCompleted) loaded.complete();
  });
  await cdp.send('Page.navigate', {'url': 'https://123.207.233.249/music/'});
  await loaded.future.timeout(const Duration(seconds: 30));
  await sub2.cancel();
  final sw = Stopwatch()..start();
  var ready = false;
  for (var i = 0; i < 60; i++) {
    await Future<void>.delayed(const Duration(seconds: 2));
    final ok = await cdp.evalValue(
        '!!document.querySelector("flutter-view, flt-glass-pane")');
    if (ok == true) {
      ready = true;
      break;
    }
  }
  print('flutterReady=$ready elapsed=${sw.elapsed.inSeconds}s');
  await Future<void>.delayed(const Duration(seconds: 2));

  print('hasFlutterView=${await cdp.evalValue('!!document.querySelector("flutter-view, flt-glass-pane")')}');
  print('bodyChildren=${await cdp.evalValue('document.body.children.length')}');
  print('bodyHtmlHead=${(await cdp.evalValue('document.body.innerHTML')).toString().substring(0, 600)}');
  print('scripts=${await cdp.evalValue('JSON.stringify(Array.from(document.scripts).map(s=>s.src))')}');
  print('resources=${await cdp.evalValue('JSON.stringify(performance.getEntriesByType("resource").map(r=>({n:r.name.split("/").slice(-2).join("/"), dur:Math.round(r.duration), size:r.transferSize})).slice(0,40))')}');
  print('== logs ==');
  for (final l in logs) {
    print(l);
  }
  await sub.cancel();
  await cdp.close();
}
