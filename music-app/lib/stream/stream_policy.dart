import 'package:flutter/foundation.dart';

import '../models/models.dart';

/// 播放流质量档位：
/// - [auto]：交由 Agent 按链路模式决定（中继下对重曲目自动降为 low，直连保持原文件）；
/// - [orig]：强制请求原始文件；
/// - [low]：强制请求 low 转码变体（Agent 不支持时自动回退原文件）。
enum StreamQuality { auto, orig, low }

extension StreamQualityWire on StreamQuality {
  /// 传给流代理 / Agent 的请求头取值。
  String get wireName {
    switch (this) {
      case StreamQuality.auto:
        return 'auto';
      case StreamQuality.orig:
        return 'orig';
      case StreamQuality.low:
        return 'low';
    }
  }

  String get label {
    switch (this) {
      case StreamQuality.auto:
        return '自动';
      case StreamQuality.orig:
        return '原文件';
      case StreamQuality.low:
        return '省流 (128K)';
    }
  }
}

/// 当前链路模式（与 ConnectionManager 同步，避免策略层依赖 WebRTC 类型）。
enum StreamRoute { unknown, direct, relay }

/// 播放流质量策略：综合链路模式（直连/中继）、曲目源文件体积/码率与 Agent
/// 转码能力，决定播放器请求原文件还是 low 变体，并供流代理 / 本地缓存读取。
class StreamPolicy extends ChangeNotifier {
  StreamPolicy({
    StreamRoute route = StreamRoute.unknown,
    bool relayLowBitrate = true,
    bool transcodeSupported = false,
    bool forceLow = false,
  })  : _route = route,
        _relayLowBitrate = relayLowBitrate,
        _transcodeSupported = transcodeSupported,
        _forceLow = forceLow;

  /// 高码率/无损扩展名：中继下优先转 low 变体。
  static const Set<String> heavyExtensions = <String>{
    'flac',
    'wav',
    'ape',
    'aiff',
    'aif',
    'wv',
  };

  /// 超过该码率（bps）的曲目视为重曲目，中继下建议转 low。
  static const int lowThresholdBps = 192000;

  StreamRoute _route;
  bool _relayLowBitrate;
  bool _transcodeSupported;
  bool _forceLow;

  StreamRoute get route => _route;
  bool get relay => _route == StreamRoute.relay;
  bool get relayLowBitrate => _relayLowBitrate;
  bool get transcodeSupported => _transcodeSupported;
  bool get forceLow => _forceLow;

  set relayLowBitrate(bool value) {
    if (_relayLowBitrate == value) return;
    _relayLowBitrate = value;
    notifyListeners();
  }

  set transcodeSupported(bool value) {
    if (_transcodeSupported == value) return;
    _transcodeSupported = value;
    notifyListeners();
  }

  set forceLow(bool value) {
    if (_forceLow == value) return;
    _forceLow = value;
    notifyListeners();
  }

  /// 由连接管理器同步当前链路模式。
  void syncRoute(StreamRoute value) {
    if (_route == value) return;
    _route = value;
    notifyListeners();
  }

  /// 会话切换 / 断开时重置链路与转码能力缓存。
  void reset() {
    final changed = _route != StreamRoute.unknown || _transcodeSupported;
    _route = StreamRoute.unknown;
    _transcodeSupported = false;
    if (changed) notifyListeners();
  }

  /// Agent 明确返回不支持转码（404/405）时短路后续探测。
  void markTranscodeUnsupported() {
    if (!_transcodeSupported) return;
    _transcodeSupported = false;
    notifyListeners();
  }

  /// 是否为高码率/无损等重曲目（中继下值得转 low 省流）。
  static bool trackNeedsLow(Track track) {
    final ext = track.ext.trim().toLowerCase().replaceFirst('.', '');
    if (heavyExtensions.contains(ext)) return true;
    if (track.size > 0 && track.duration > 0) {
      final bps = track.size * 8 / track.duration;
      if (bps > lowThresholdBps) return true;
    }
    return false;
  }

  /// 是否应该为该曲目提前准备 low 变体（不考虑 Agent 转码能力）。
  bool shouldPrepareLow(Track track) {
    if (!trackNeedsLow(track)) return false;
    if (_forceLow) return true;
    return relay && _relayLowBitrate;
  }

  /// 是否应该为该曲目请求/缓存 low 128K 变体（不考虑 Agent 转码能力）。
  ///
  /// 规则：收藏曲目保留原码率（仅中继省流/强制省流时才用 low）；
  /// 非收藏的重曲目一律使用 128K 省流，与直连/中继及中继省流开关无关；
  /// 本身 ≤192K 的轻曲目直接使用原文件。
  bool shouldRequestLow(Track track, {bool favorite = true}) {
    if (!trackNeedsLow(track)) return false;
    if (!favorite) return true;
    return shouldPrepareLow(track);
  }

  /// 针对单曲计算的播放质量档位。
  ///
  /// [origCached] 为 true 且未强制省流时，说明原文件已在本地缓存：直接请求
  /// 本地 orig 变体（曲目边界自然升档，无需播放中途切源）。
  /// [favorite] 为曲目当前是否收藏：非收藏重曲目一律优先 low 128K。
  StreamQuality qualityFor(
    Track track, {
    bool origCached = false,
    bool favorite = true,
  }) {
    if (!_forceLow && origCached) return StreamQuality.orig;
    if (!trackNeedsLow(track)) return StreamQuality.orig;
    if (!shouldRequestLow(track, favorite: favorite)) return StreamQuality.auto;
    if (!_transcodeSupported) return StreamQuality.auto;
    return StreamQuality.low;
  }

  /// 策略侧的中文概览（供诊断面板展示）。
  String describe() {
    final buffer = StringBuffer();
    switch (_route) {
      case StreamRoute.relay:
        buffer.write('中继');
        break;
      case StreamRoute.direct:
        buffer.write('直连');
        break;
      case StreamRoute.unknown:
        buffer.write('链路未知');
        break;
    }
    buffer.write(_relayLowBitrate ? ' · 中继省流开' : ' · 中继省流关');
    if (_forceLow) buffer.write(' · 强制 low');
    buffer.write(_transcodeSupported ? ' · 转码可用' : ' · 转码未知/不可用');
    return buffer.toString();
  }
}
