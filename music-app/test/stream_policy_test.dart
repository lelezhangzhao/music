import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/stream/stream_policy.dart';

void main() {
  const flacTrack = Track(
    id: 'h1',
    title: '重曲',
    artist: '歌手',
    ext: 'flac',
    size: 30000000,
    duration: 240,
  );
  const mp3Track = Track(
    id: 'l1',
    title: '轻曲',
    artist: '歌手',
    ext: 'mp3',
    size: 4000000,
    duration: 240,
  );
  const highBitrateMp3 = Track(
    id: 'm1',
    title: '高码率',
    artist: '歌手',
    ext: 'mp3',
    size: 9000000,
    duration: 200,
  );

  group('StreamPolicy 曲目判定', () {
    test('无损/高码率扩展名与码率阈值判定', () {
      expect(StreamPolicy.trackNeedsLow(flacTrack), isTrue);
      expect(StreamPolicy.trackNeedsLow(mp3Track), isFalse);
      expect(StreamPolicy.trackNeedsLow(highBitrateMp3), isTrue);
      const upper = Track(
        id: 'u1',
        title: '大',
        artist: '手',
        ext: ' .WAV ',
        size: 0,
        duration: 0,
      );
      expect(StreamPolicy.trackNeedsLow(upper), isTrue);
      const empty = Track(id: 'e1', title: '空', artist: '手', ext: 'mp3');
      expect(StreamPolicy.trackNeedsLow(empty), isFalse);
      const nearThreshold = Track(
        id: 'n1',
        title: '临界',
        artist: '手',
        ext: 'mp3',
        size: 4800000,
        duration: 200, // 192000 bps，恰好不超阈值
      );
      expect(StreamPolicy.trackNeedsLow(nearThreshold), isFalse);
    });

    test('质量档位随链路与转码能力变化', () {
      final policy = StreamPolicy();
      expect(policy.route, StreamRoute.unknown);
      expect(policy.relayLowBitrate, isTrue);
      expect(policy.transcodeSupported, isFalse);
      expect(policy.forceLow, isFalse);
      expect(policy.shouldPrepareLow(flacTrack), isFalse);
      expect(policy.qualityFor(flacTrack), StreamQuality.auto);

      policy.syncRoute(StreamRoute.relay);
      expect(policy.relay, isTrue);
      expect(policy.shouldPrepareLow(flacTrack), isTrue);
      // 未确认 Agent 支持转码前仍请求 auto
      expect(policy.qualityFor(flacTrack), StreamQuality.auto);

      policy.transcodeSupported = true;
      expect(policy.qualityFor(flacTrack), StreamQuality.low);
      // 轻曲目始终请求原文件
      expect(policy.qualityFor(mp3Track), StreamQuality.orig);

      policy.relayLowBitrate = false;
      expect(policy.shouldPrepareLow(flacTrack), isFalse);
      expect(policy.qualityFor(flacTrack), StreamQuality.auto);

      policy.syncRoute(StreamRoute.direct);
      policy.forceLow = true;
      expect(policy.shouldPrepareLow(flacTrack), isTrue);
      expect(policy.qualityFor(flacTrack), StreamQuality.low);
    });

    test('已缓存原文件时起播自动升档 orig，强制 low 例外', () {
      final policy = StreamPolicy(
        route: StreamRoute.relay,
        transcodeSupported: true,
      );
      expect(policy.qualityFor(flacTrack), StreamQuality.low);
      // 原文件已在本地缓存：曲目边界直接请求 orig（本地命中）
      expect(
        policy.qualityFor(flacTrack, origCached: true),
        StreamQuality.orig,
      );
      // 重曲目在直连/未知链路同样优先本地 orig
      policy.syncRoute(StreamRoute.unknown);
      expect(
        policy.qualityFor(flacTrack, origCached: true),
        StreamQuality.orig,
      );
      // 强制省流优先 low
      policy.forceLow = true;
      expect(policy.qualityFor(flacTrack, origCached: true), StreamQuality.low);
      // 非重曲目始终 orig
      policy.forceLow = false;
      expect(policy.qualityFor(mp3Track, origCached: false), StreamQuality.orig);
    });

    test('非收藏重曲目一律请求 low，与链路模式和中继省流开关无关', () {
      final policy = StreamPolicy(
        route: StreamRoute.direct,
        transcodeSupported: true,
      );
      // 收藏重曲目在直连下保留原码率
      expect(policy.shouldPrepareLow(flacTrack), isFalse);
      expect(policy.shouldRequestLow(flacTrack), isFalse);
      expect(policy.qualityFor(flacTrack), StreamQuality.auto);
      // 非收藏重曲目在直连下也请求 128K
      expect(policy.shouldRequestLow(flacTrack, favorite: false), isTrue);
      expect(
        policy.qualityFor(flacTrack, favorite: false),
        StreamQuality.low,
      );
      // 轻曲目无论是否收藏都走原文件
      expect(policy.shouldRequestLow(mp3Track, favorite: false), isFalse);
      expect(policy.qualityFor(mp3Track, favorite: false), StreamQuality.orig);

      // 中继且关闭中继省流：收藏跟随 auto，非收藏仍强制 low
      policy.syncRoute(StreamRoute.relay);
      policy.relayLowBitrate = false;
      expect(policy.shouldRequestLow(flacTrack), isFalse);
      expect(policy.qualityFor(flacTrack), StreamQuality.auto);
      expect(policy.qualityFor(flacTrack, favorite: false), StreamQuality.low);

      // Agent 未确认转码能力时回退 auto，避免请求不存在的变体
      policy.transcodeSupported = false;
      expect(policy.qualityFor(flacTrack, favorite: false), StreamQuality.auto);
      expect(policy.shouldRequestLow(flacTrack, favorite: false), isTrue);

      // 非收藏已有本地 orig 存量时直接命中本地原文件，forceLow 除外
      policy.transcodeSupported = true;
      expect(
        policy.qualityFor(flacTrack, origCached: true, favorite: false),
        StreamQuality.orig,
      );
      policy.forceLow = true;
      expect(
        policy.qualityFor(flacTrack, origCached: true, favorite: false),
        StreamQuality.low,
      );
    });

    test('变更通知去重与 reset/markTranscodeUnsupported 行为', () {
      final policy = StreamPolicy();
      var notified = 0;
      policy.addListener(() => notified++);

      policy.syncRoute(StreamRoute.relay);
      policy.syncRoute(StreamRoute.relay);
      expect(notified, 1);

      policy.relayLowBitrate = false;
      policy.relayLowBitrate = false;
      expect(notified, 2);

      policy.forceLow = true;
      expect(notified, 3);

      policy.transcodeSupported = true;
      expect(notified, 4);
      policy.transcodeSupported = true;
      expect(notified, 4);

      policy.markTranscodeUnsupported();
      expect(policy.transcodeSupported, isFalse);
      expect(notified, 5);
      policy.markTranscodeUnsupported();
      expect(notified, 5);

      policy.reset();
      expect(policy.route, StreamRoute.unknown);
      expect(policy.transcodeSupported, isFalse);
      // reset 保留用户偏好开关
      expect(policy.relayLowBitrate, isFalse);
      expect(policy.forceLow, isTrue);
      expect(notified, 6); // 仅 route 变化触发一次通知（transcodeSupported 已为 false）
      policy.reset();
      expect(notified, 6);
    });

    test('概览与线协议名称', () {
      final policy = StreamPolicy(route: StreamRoute.relay);
      expect(policy.describe(), '中继 · 中继省流开 · 转码未知/不可用');
      policy
        ..forceLow = true
        ..transcodeSupported = true;
      expect(policy.describe(), '中继 · 中继省流开 · 强制 low · 转码可用');
      policy.syncRoute(StreamRoute.direct);
      expect(policy.describe(), startsWith('直连 · 中继省流开'));
      policy.syncRoute(StreamRoute.unknown);
      expect(policy.describe(), startsWith('链路未知'));

      expect(StreamQuality.auto.wireName, 'auto');
      expect(StreamQuality.orig.wireName, 'orig');
      expect(StreamQuality.low.wireName, 'low');
      expect(StreamQuality.auto.label, '自动');
      expect(StreamQuality.orig.label, '原文件');
      expect(StreamQuality.low.label, '省流 (128K)');
    });
  });
}
