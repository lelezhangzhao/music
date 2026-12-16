import 'dart:async';
import 'dart:io';

import 'cdp_lib.dart';
import 'cdp_login_probe.dart' show E2e, findPageWs;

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

  await cdp.evalValue('document.querySelector("flt-semantics-placeholder")?.click()');
  await Future<void>.delayed(const Duration(milliseconds: 400));
  print('hasController=${await cdp.evalValue('!!navigator.serviceWorker.controller')}');

  // 播放器栏在当前截图中占底部，进度条位于 y≈748，轨道 x≈84..1235
  // 点击到 60% 位置触发 seek
  const y = 748.0;
  final x = 84.0 + (1235.0 - 84.0) * 0.6;
  print('clicking slider at x=$x y=$y');
  await cdp.send('Input.dispatchMouseEvent', {
    'type': 'mouseMoved', 'x': x, 'y': y,
  });
  await cdp.send('Input.dispatchMouseEvent', {
    'type': 'mousePressed', 'x': x, 'y': y, 'button': 'left', 'clickCount': 1,
  });
  await cdp.send('Input.dispatchMouseEvent', {
    'type': 'mouseReleased', 'x': x, 'y': y, 'button': 'left', 'clickCount': 1,
  });
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-seek-1.5s.png');
  await Future<void>.delayed(const Duration(seconds: 3));
  await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-seek-4.5s.png');

  // 暂停/继续播放
  final clickedPause = await e2e.clickWhere(
      (n) => (n['text'] == '暂停') || (n['label'] == '暂停'),
      desc: '暂停');
  print('clickedPause=$clickedPause');
  await Future<void>.delayed(const Duration(milliseconds: 800));
  final clickedPlay = await e2e.clickWhere(
      (n) => (n['text'] == '播放') || (n['label'] == '播放'),
      desc: '播放');
  print('clickedPlay=$clickedPlay');
  await Future<void>.delayed(const Duration(seconds: 2));
  await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-resume.png');

  print('== logs ==');
  for (final l in e2e.logs) {
    print(l);
  }

  await e2e.dispose();
  await cdp.close();
}
