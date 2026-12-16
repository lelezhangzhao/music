import 'dart:async';
import 'dart:convert';

import 'cdp_lib.dart';
import 'cdp_login_probe.dart' show E2e, findPageWs;

/// 打开生产地址并输出登录页语义树，供后续步骤定位输入框。
Future<void> main(List<String> args) async {
  final url = args.isNotEmpty ? args[0] : 'https://123.207.233.249/music/';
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
  await cdp.send('Page.navigate', {'url': url});
  await loaded.future.timeout(const Duration(seconds: 30));
  await sub.cancel();
  await Future<void>.delayed(const Duration(seconds: 6));

  print('title=${await cdp.evalValue('document.title')}');
  print('location=${await cdp.evalValue('location.href')}');
  await cdp.evalValue(
      'document.querySelector("flt-semantics-placeholder")?.click()');
  await Future<void>.delayed(const Duration(milliseconds: 800));

  print('== semantic nodes ==');
  for (final n in await e2e.semantics()) {
    print(jsonEncode(n));
  }
  print('== dom inputs ==');
  print(await cdp.evalValue('''
JSON.stringify(Array.from(document.querySelectorAll('input,textarea')).map(e => ({tag:e.tagName, type:e.type, value:e.value, aria:e.getAttribute('aria-label'), ph:e.placeholder})))
'''));
  await e2e.screenshot('/home/zhangzhao/音乐/logs/prod-login-page.png');

  print('== logs ==');
  for (final l in e2e.logs) {
    print(l);
  }
  await e2e.dispose();
  await cdp.close();
}
