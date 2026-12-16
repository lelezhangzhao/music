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

class E2e {
  E2e(this.cdp);
  final Cdp cdp;
  final List<String> logs = [];
  final _subs = <StreamSubscription>[];

  void captureLogs() {
    _subs.add(cdp.events.listen((event) {
      if (event.method == 'Runtime.consoleAPICalled') {
        final args = (event.params['args'] as List?) ?? [];
        final text = args
            .map((a) =>
                ((a as Map)['value'] ?? (a as Map)['description'] ?? '')
                    .toString())
            .join(' ');
        if (event.params['type'] == 'error' || event.params['type'] == 'warning') {
          logs.add('[console.${event.params['type']}] $text');
        }
      } else if (event.method == 'Runtime.exceptionThrown') {
        final details = event.params['exceptionDetails'] as Map?;
        logs.add(
            '[exception] ${details?['text']} ${details?['exception']?['description'] ?? ''}');
      } else if (event.method == 'Log.entryAdded') {
        final entry = event.params['entry'] as Map?;
        final level = entry?['level'];
        if (level == 'error') {
          logs.add(
              '[log.error] ${entry?['source']}: ${entry?['text']} ${entry?['url'] ?? ''}');
        }
      } else if (event.method == 'Network.requestWillBeSent') {
        final req = event.params['request'] as Map?;
        final url = req?['url']?.toString() ?? '';
        if (url.contains('/stream/') || url.contains('/api/') || url.contains('/ws/')) {
          logs.add('[net.req] ${req?['method']} $url');
        }
      } else if (event.method == 'Network.responseReceived') {
        final resp = event.params['response'] as Map?;
        final url = resp?['url']?.toString() ?? '';
        if (url.contains('/stream/') || url.contains('/api/') || url.contains('/ws/')) {
          logs.add('[net.resp] ${resp?['status']} $url');
        }
      } else if (event.method == 'Network.webSocketFrameSent') {
        final data = event.params['response']?['payloadData']?.toString() ?? '';
        if (data.isNotEmpty) logs.add('[ws.sent] ${data.substring(0, data.length > 160 ? 160 : data.length)}');
      } else if (event.method == 'Network.webSocketFrameReceived') {
        final data = event.params['response']?['payloadData']?.toString() ?? '';
        if (data.isNotEmpty) logs.add('[ws.recv] ${data.substring(0, data.length > 160 ? 160 : data.length)}');
      } else if (event.method == 'Network.webSocketClosed') {
        logs.add('[ws.closed] ${event.params['url'] ?? ''}');
      } else if (event.method == 'Network.loadingFailed') {
        final err = event.params;
        logs.add('[net.fail] ${err['errorText']} blocked=${err['blockedReason']} type=${err['type']}');
      }
    }));
  }

  Future<void> dispose() async {
    for (final s in _subs) {
      await s.cancel();
    }
  }

  Future<List<Map<String, dynamic>>> semantics() async {
    final raw = await cdp.evalValue('''
(() => {
  const out = [];
  const seen = new Set();
  document.querySelectorAll('flt-semantics').forEach(el => {
    const r = el.getBoundingClientRect();
    const label = el.getAttribute('aria-label') || '';
    const role = el.getAttribute('role') || '';
    const text = (el.childElementCount === 0 ? (el.textContent || '') : '').trim();
    const ariaValue = el.getAttribute('aria-valuetext') || el.getAttribute('aria-valuenow') || '';
    if ((label || text || ariaValue) && r.width > 0 && r.height > 0) {
      const key = [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height), role, label, text, ariaValue].join('|');
      if (!seen.has(key)) {
        seen.add(key);
        out.push({role, label, text: text.slice(0, 160), value: ariaValue, x: Math.round(r.x), y: Math.round(r.y), w: Math.round(r.width), h: Math.round(r.height)});
      }
    }
  });
  return JSON.stringify(out);
})()
''');
    final list = (jsonDecode(raw as String) as List)
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
    return list;
  }

  Future<bool> clickWhere(bool Function(Map<String, dynamic>) test,
      {String? desc}) async {
    final nodes = await semantics();
    for (final node in nodes) {
      if (test(node)) {
        final x = (node['x'] as int) + (node['w'] as int) / 2;
        final y = (node['y'] as int) + (node['h'] as int) / 2;
        await clickAt(x, y);
        print('clicked ${desc ?? node['text'] ?? node['label']} at ($x,$y)');
        return true;
      }
    }
    print('NOT FOUND click target: ${desc ?? test}');
    return false;
  }

  Future<void> clickAt(num x, num y) async {
    await cdp.send('Input.dispatchMouseEvent', {
      'type': 'mouseMoved',
      'x': x,
      'y': y,
    });
    await cdp.send('Input.dispatchMouseEvent', {
      'type': 'mousePressed',
      'x': x,
      'y': y,
      'button': 'left',
      'clickCount': 1,
    });
    await cdp.send('Input.dispatchMouseEvent', {
      'type': 'mouseReleased',
      'x': x,
      'y': y,
      'button': 'left',
      'clickCount': 1,
    });
  }

  Future<void> screenshot(String path) async {
    final shot = await cdp.send('Page.captureScreenshot', {'format': 'png'});
    final bytes = base64Decode(shot['data'] as String);
    await File(path).writeAsBytes(bytes);
    print('screenshot=$path');
  }

  Future<String> pageSummary() async {
    final nodes = await semantics();
    final buffer = StringBuffer();
    for (final n in nodes) {
      final parts = <String>[];
      if ((n['role'] as String).isNotEmpty) parts.add('[${n['role']}]');
      if ((n['label'] as String).isNotEmpty) parts.add('label="${n['label']}"');
      if ((n['text'] as String).isNotEmpty) parts.add('text="${n['text']}"');
      if ((n['value'] as String).isNotEmpty) parts.add('value="${n['value']}"');
      if (parts.isNotEmpty) {
        buffer.writeln('${parts.join(' ')} rect=(${n['x']},${n['y']},${n['w']}x${n['h']})');
      }
    }
    return buffer.toString();
  }
}

Future<void> main(List<String> args) async {
  final wsUrl = await findPageWs();
  final cdp = Cdp();
  await cdp.connect(wsUrl);
  final e2e = E2e(cdp);
  e2e.captureLogs();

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
  final sub = cdp.events.listen((e) {
    if (e.method == 'Page.loadEventFired' && !loaded.isCompleted) {
      loaded.complete();
    }
  });
  await cdp.send('Page.navigate', {'url': 'http://127.0.0.1:5000/'});
  await loaded.future.timeout(const Duration(seconds: 20));
  await sub.cancel();
  await Future<void>.delayed(const Duration(seconds: 4));

  await cdp.evalValue('document.querySelector("flt-semantics-placeholder")?.click()');
  await Future<void>.delayed(const Duration(milliseconds: 800));
  print('== login page summary ==');
  print(await e2e.pageSummary());

  final clicked = await e2e.clickWhere(
      (n) => (n['role'] == 'button') && (n['text'] == '连接并登录'),
      desc: '登录按钮');
  if (!clicked) {
    await cdp.close();
    return;
  }

  // 等待首页或错误出现
  String? errorText;
  String? homeSign;
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 700));
    final nodes = await e2e.semantics();
    final texts = nodes.map((n) => '${n['text']}${n['label']}${n['value']}').join(' ');
    if (texts.contains('登录失败') || texts.contains('无法连接控制服务器')) {
      errorText = texts;
      break;
    }
    if (texts.contains('全部曲库') || texts.contains('搜索歌曲、歌手、专辑') || texts.contains('我的收藏')) {
      homeSign = 'home';
      break;
    }
  }
  print('homeSign=$homeSign error=${errorText != null}');
  await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-after-login.png');

  await Future<void>.delayed(const Duration(seconds: 5));
  print('== after 5s summary ==');
  final summary = await e2e.pageSummary();
  print(summary.length > 9000 ? summary.substring(0, 9000) : summary);
  await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-home.png');

  print('localStorage keys=${await cdp.evalValue('JSON.stringify(Object.keys(localStorage))')}');

  print('== logs ==');
  for (final l in e2e.logs) {
    print(l);
  }

  await e2e.dispose();
  await cdp.close();
}
