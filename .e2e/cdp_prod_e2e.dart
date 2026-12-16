import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'cdp_lib.dart';
import 'cdp_login_probe.dart' show E2e, findPageWs;

/// 生产环境端到端测试：
/// https://123.207.233.249/music/ 登录 lelezhangzhao → P2P 直连 → 播放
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

  // 确保在登录页（若已登录则先是首页）
  await cdp.evalValue(
      'document.querySelector("flt-semantics-placeholder")?.click()');
  await Future<void>.delayed(const Duration(milliseconds: 600));
  var summary = await e2e.pageSummary();
  if (!summary.contains('连接并登录')) {
    print('not on login page; summary head: ${summary.substring(0, 200)}');
  }

  // 已登录过则直接跳到首页判断
  if (!summary.contains('全部曲库')) {
    // 点击密码输入框（画布坐标：x=640, y=548），输入密码
    await e2e.clickAt(640, 548);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await cdp.send('Input.insertText',
        {'text': Platform.environment['MUSIC_TEST_PASSWORD'] ?? ''});
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await e2e.screenshot('/home/zhangzhao/音乐/logs/prod-login-filled.png');

    final clicked = await e2e.clickWhere(
        (n) => (n['role'] == 'button') && (n['text'] == '连接并登录'),
        desc: '登录按钮');
    print('clickedLogin=$clicked');

    // 等待首页或错误
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      summary = await e2e.pageSummary();
      if (summary.contains('全部曲库')) break;
      if (summary.contains('登录失败') ||
          summary.contains('无法连接') ||
          summary.contains('密码')) {
        print('login error-ish: $summary');
        break;
      }
    }
  }
  summary = await e2e.pageSummary();
  final home = summary.contains('全部曲库');
  print('home=$home');
  if (!home) {
    await e2e.screenshot('/home/zhangzhao/音乐/logs/prod-login-fail.png');
    print(summary.length > 3000 ? summary.substring(summary.length - 3000) : summary);
    await e2e.screenshot('/home/zhangzhao/音乐/logs/prod-login-fail.png');
    for (final l in e2e.logs) {
      print(l);
    }
    await e2e.dispose();
    await cdp.close();
    return;
  }

  // 等待连接状态
  String? pill;
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 700));
    final s = await e2e.pageSummary();
    if (s.contains('P2P 直连')) {
      pill = 'P2P 直连';
      break;
    }
    if (s.contains('中继')) {
      pill = '中继';
      break;
    }
    if (s.contains('已连接')) {
      pill = '已连接';
      break;
    }
  }
  print('pill=$pill');
  print('swController=${await cdp.evalValue('!!navigator.serviceWorker.controller')}');
  await e2e.screenshot('/home/zhangzhao/音乐/logs/prod-home.png');

  // 播放第一首歌
  final tnodes = await e2e.semantics();
  Map<String, dynamic>? first;
  for (final n in tnodes) {
    final label = (n['label'] as String?) ?? '';
    if (n['role'] == 'group' && label.contains('\n') && (n['w'] as int) > 1000) {
      first = n;
      break;
    }
  }
  if (first != null) {
    print('playing: ${(first['label'] as String).replaceAll('\n', ' | ')}');
    await e2e.clickAt((first['x'] as int) + 300.0,
        (first['y'] as int) + (first['h'] as int) / 2);
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final s = await e2e.pageSummary();
      if (s.contains('暂停') || s.contains('正在通过')) break;
    }
    await Future<void>.delayed(const Duration(seconds: 5));
    await e2e.screenshot('/home/zhangzhao/音乐/logs/prod-playing.png');
    final s = await e2e.pageSummary();
    final idx = s.indexOf('播放列表');
    print('player tail: ${idx >= 0 ? s.substring(idx).replaceAll('\n', ' | ') : s.substring(s.length > 800 ? s.length - 800 : 0)}');
  } else {
    print('NO TRACK GROUP FOUND');
  }

  print('== error/fail logs ==');
  for (final l in e2e.logs) {
    if (l.contains('error') ||
        l.contains('exception') ||
        l.contains('fail') ||
        l.contains('409') ||
        l.contains('500')) {
      print(l);
    }
  }
  print('== stream/session logs ==');
  for (final l in e2e.logs) {
    if (l.contains('/stream/') ||
        l.contains('connect/session') ||
        l.contains('session_ok') ||
        l.contains('[ws.sent] {"type":"offer"') ||
        l.contains('"type":"answer"')) {
      print(l.length > 220 ? l.substring(0, 220) : l);
    }
  }

  await e2e.dispose();
  await cdp.close();
}
