import 'dart:async';

import 'cdp_lib.dart';
import 'cdp_login_probe.dart' show E2e, findPageWs;

/// 最终回归：强制刷新页面（使用新构建产物）→ 自动恢复登录态 →
/// 自动建立 P2P 直连 → 播放一首歌，收集 console/network 错误。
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
  await cdp.send('Page.reload', {'ignoreCache': true});
  await loaded.future.timeout(const Duration(seconds: 20));
  await sub.cancel();
  await Future<void>.delayed(const Duration(seconds: 5));

  await cdp.evalValue(
      'document.querySelector("flt-semantics-placeholder")?.click()');
  await Future<void>.delayed(const Duration(milliseconds: 800));

  final nodes = await e2e.semantics();
  final hasHome = nodes.any((n) =>
      '${n['text']}${n['label']}'.contains('全部曲库'));
  print('hasHome=$hasHome');
  print('swController=${await cdp.evalValue('!!navigator.serviceWorker.controller')}');

  // 等 P2P 连接建立（顶部胶囊出现「直连」或「已连接」）
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 700));
    final s = await e2e.pageSummary();
    if (s.contains('P2P 直连') || s.contains('已连接')) {
      print('pill ready after ${i * 700}ms');
      break;
    }
  }
  await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-final-home.png');

  // 点第一首歌
  final tnodes = await e2e.semantics();
  Map<String, dynamic>? first;
  for (final n in tnodes) {
    final label = (n['label'] as String?) ?? '';
    if (n['role'] == 'group' &&
        label.contains('\n') &&
        (n['w'] as int) > 1000) {
      first = n;
      break;
    }
  }
  if (first != null) {
    print('playing: ${(first['label'] as String).replaceAll('\n', ' | ')}');
    await e2e.clickAt(
        (first['x'] as int) + 300.0, (first['y'] as int) + (first['h'] as int) / 2);
    await Future<void>.delayed(const Duration(seconds: 5));
    await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-final-playing.png');
  } else {
    print('NO TRACK FOUND');
  }

  print('== errors/warnings ==');
  final bad = e2e.logs
      .where((l) => l.contains('error') || l.contains('exception') || l.contains('fail'))
      .toList();
  if (bad.isEmpty) {
    print('(none)');
  } else {
    for (final l in bad) {
      print(l);
    }
  }
  print('== stream network ==');
  for (final l in e2e.logs) {
    if (l.contains('/stream/')) print(l);
  }

  await e2e.dispose();
  await cdp.close();
}
