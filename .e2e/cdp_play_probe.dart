import 'dart:async';
import 'dart:convert';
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

  print('== page state ==');
  print('title=${await cdp.evalValue('document.title')}');
  print('hasController=${await cdp.evalValue('!!navigator.serviceWorker.controller')}');
  print('swRegistrations=${await cdp.evalValue('''
(async () => {
  const regs = await navigator.serviceWorker.getRegistrations();
  return JSON.stringify(regs.map(r => ({scope: r.scope, active: r.active ? r.active.scriptURL : null})));
})()
''', awaitPromise: true)}');
  print('localStorage=${await cdp.evalValue('JSON.stringify(Object.keys(localStorage))')}');

  await cdp.evalValue('document.querySelector("flt-semantics-placeholder")?.click()');
  await Future<void>.delayed(const Duration(milliseconds: 500));

  print('== before play (summary) ==');
  print(await e2e.pageSummary());

  // 点击第一首歌曲（group 节点，避开右侧收藏按钮）
  final trackNodes = await e2e.semantics();
  Map<String, dynamic>? firstTrack;
  for (final n in trackNodes) {
    final label = (n['label'] as String?) ?? '';
    if ((n['role'] as String?) == 'group' && label.contains('\n') && (n['w'] as int) > 1000) {
      firstTrack = n;
      break;
    }
  }
  if (firstTrack == null) {
    print('NO TRACK GROUP FOUND');
    await cdp.close();
    return;
  }
  final trackLabel = (firstTrack['label'] as String).replaceAll('\n', ' | ');
  print('clicking track: $trackLabel');
  await e2e.clickAt((firstTrack['x'] as int) + 300.0, (firstTrack['y'] as int) + (firstTrack['h'] as int) / 2);

  // 等待播放栏出现与进度推进
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final summary = await e2e.pageSummary();
    if (summary.contains('暂停') || summary.contains('正在通过') || summary.contains('00:0')) {
      break;
    }
  }
  await Future<void>.delayed(const Duration(seconds: 5));
  print('== after play 5s ==');
  final s1 = await e2e.pageSummary();
  print(s1.length > 6000 ? s1.substring(s1.length - 6000) : s1);
  await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-playing.png');

  // 采集一次进度条（slider）节点与时间文本
  final afterPlayNodes = await e2e.semantics();
  Map<String, dynamic>? slider;
  for (final n in afterPlayNodes) {
    final role = (n['role'] as String?) ?? '';
    final value = (n['value'] as String?) ?? '';
    if (role == 'slider' || value.contains(':')) {
      print('candidate slider node: $n');
      if (role == 'slider' && slider == null) slider = n;
    }
  }
  final times = <String>[];
  for (final n in afterPlayNodes) {
    final t = ((n['text'] as String?) ?? '') + ((n['label'] as String?) ?? '') + ((n['value'] as String?) ?? '');
    if (RegExp(r'^\d{2}:\d{2}$').hasMatch(t.trim())) times.add(t.trim());
  }
  print('time labels after 5s: $times');

  // 拖动进度条到 60% 位置
  if (slider != null) {
    final sx = (slider['x'] as int).toDouble();
    final sw = (slider['w'] as int).toDouble();
    final sy = (slider['y'] as int).toDouble() + (slider['h'] as int) / 2;
    final targetX = sx + sw * 0.6;
    print('seeking slider from (${slider['x']},${slider['y']},${slider['w']}x${slider['h']}) -> x=$targetX');
    await cdp.send('Input.dispatchMouseEvent', {
      'type': 'mouseMoved', 'x': sx + 4, 'y': sy,
    });
    await cdp.send('Input.dispatchMouseEvent', {
      'type': 'mousePressed', 'x': sx + 4, 'y': sy, 'button': 'left', 'clickCount': 1,
    });
    await cdp.send('Input.dispatchMouseEvent', {
      'type': 'mouseMoved', 'x': targetX, 'y': sy, 'button': 'left',
    });
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await cdp.send('Input.dispatchMouseEvent', {
      'type': 'mouseReleased', 'x': targetX, 'y': sy, 'button': 'left', 'clickCount': 1,
    });
  } else {
    print('NO SLIDER NODE FOUND');
  }
  await Future<void>.delayed(const Duration(seconds: 3));
  final afterSeekNodes = await e2e.semantics();
  final times2 = <String>[];
  for (final n in afterSeekNodes) {
    final t = ((n['text'] as String?) ?? '') + ((n['label'] as String?) ?? '') + ((n['value'] as String?) ?? '');
    if (RegExp(r'^\d{2}:\d{2}$').hasMatch(t.trim())) times2.add(t.trim());
  }
  print('time labels after seek+3s: $times2');
  await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-after-seek.png');

  // 下一首
  final beforeNext = await e2e.pageSummary();
  final clickedNext = await e2e.clickWhere(
      (n) => (n['text'] == '下一首') || (n['label'] == '下一首'),
      desc: '下一首');
  print('clickedNext=$clickedNext');
  await Future<void>.delayed(const Duration(seconds: 4));
  final afterNext = await e2e.pageSummary();
  print('== after next (tail) ==');
  print(afterNext.length > 3000 ? afterNext.substring(afterNext.length - 3000) : afterNext);
  await e2e.screenshot('/home/zhangzhao/音乐/logs/probe-after-next.png');

  // 检查错误提示
  final errNodes = (await e2e.semantics()).where((n) {
    final t = '${n['text']}${n['label']}${n['value']}';
    return t.contains('失败') || t.contains('错误');
  }).toList();
  print('error-ish nodes: $errNodes');

  print('== logs ==');
  for (final l in e2e.logs) {
    print(l);
  }

  await e2e.dispose();
  await cdp.close();
}
