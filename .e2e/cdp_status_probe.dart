import 'dart:async';
import 'dart:io';

import 'cdp_lib.dart';
import 'cdp_login_probe.dart' show E2e, findPageWs;

/// 用法: dart cdp_status_probe.dart <screenshotPath> [waitMs]
/// 打印页面中与连接状态相关的语义节点并截图。
Future<void> main(List<String> args) async {
  final shotPath = args.isNotEmpty
      ? args[0]
      : '/home/zhangzhao/音乐/logs/probe-status.png';
  final waitMs = args.length > 1 ? int.parse(args[1]) : 0;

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
  await cdp.evalValue(
      'document.querySelector("flt-semantics-placeholder")?.click()');
  await Future<void>.delayed(const Duration(milliseconds: 400));
  if (waitMs > 0) {
    await Future<void>.delayed(Duration(milliseconds: waitMs));
  }

  final nodes = await e2e.semantics();
  const keys = ['直连', '中继', '重连', '连接中', '未连接', '已连接', '断开', '离线', '失败', '错误'];
  print('== status-ish nodes ==');
  for (final n in nodes) {
    final t = '${n['role']}|${n['label']}|${n['text']}|${n['value']}';
    if (keys.any(t.contains)) {
      print('${t.replaceAll('\n', ' ')} rect=(${n['x']},${n['y']},${n['w']}x${n['h']})');
    }
  }
  print('title=${await cdp.evalValue('document.title')}');
  await e2e.screenshot(shotPath);

  if (e2e.logs.isNotEmpty) {
    print('== recent logs ==');
    final tail = e2e.logs.length > 25 ? e2e.logs.sublist(e2e.logs.length - 25) : e2e.logs;
    for (final l in tail) {
      print(l);
    }
  }
  await e2e.dispose();
  await cdp.close();
}
