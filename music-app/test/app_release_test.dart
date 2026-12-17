import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/app_release.dart';
import 'package:music_app/services/api_client.dart';
import 'package:music_app/update/delta_patcher.dart';

Map<String, dynamic> _manifestJson() => {
      'package_name': 'com.localmusic.music_app',
      'version_code': 3,
      'version_name': '0.3.0',
      'min_supported_version_code': 2,
      'mandatory': true,
      'apk_url': '/api/v1/app/release/files/app-3.apk',
      'apk_sha256': 'AA' * 32,
      'apk_size': 60000000,
      'signer_sha256': 'BB' * 32,
      'notes': '播放模式与热更新',
      'published_at': '2026-12-17T01:00:00Z',
      'patches': [
        {
          'from_version_code': 2,
          'from_apk_sha256': 'CC' * 32,
          'from_size': 50000000,
          'to_version_code': 3,
          'url': '/api/v1/app/release/files/patch-3-from-2.patch',
          'size': 1200000,
          'sha256': 'DD' * 32,
        },
        {
          'from_version_code': 1,
          'from_apk_sha256': 'EE' * 32,
          'from_size': 55000000,
          'to_version_code': 3,
          'url': '/api/v1/app/release/files/patch-3-from-1.patch',
          'size': 2000000,
          'sha256': 'FF' * 32,
        },
      ],
    };

void main() {
  test('AppReleaseInfo 解析与序列化', () {
    final info = AppReleaseInfo.fromJson(_manifestJson());
    expect(info.packageName, 'com.localmusic.music_app');
    expect(info.versionCode, 3);
    expect(info.versionName, '0.3.0');
    expect(info.minSupportedVersionCode, 2);
    expect(info.mandatory, isTrue);
    expect(info.apkSha256, 'aa' * 32);
    expect(info.signerSha256, 'bb' * 32);
    expect(info.patches.length, 2);
    final patch = info.patches.first;
    expect(patch.fromVersionCode, 2);
    expect(patch.toVersionCode, 3);
    expect(patch.url, '/api/v1/app/release/files/patch-3-from-2.patch');
    expect(patch.size, 1200000);

    final roundTrip = AppReleaseInfo.fromJson(
      jsonDecode(jsonEncode(info.toJson())) as Map<String, dynamic>,
    );
    expect(roundTrip.versionCode, info.versionCode);
    expect(roundTrip.notes, info.notes);
    expect(roundTrip.patches.length, 2);
    expect(roundTrip.patches[1].fromApkSha256, 'ee' * 32);
  });

  test('patchFrom 按版本、minSupported 与安装包 SHA 匹配差分补丁', () {
    final info = AppReleaseInfo.fromJson(_manifestJson());
    expect(
      info.patchFrom(fromVersionCode: 2, fromApkSha256: 'cc' * 32)?.size,
      1200000,
    );
    // SHA 不匹配时不使用补丁
    expect(info.patchFrom(fromVersionCode: 2, fromApkSha256: '11' * 32), isNull);
    // 低于 min_supported_version_code（2）只能全量
    expect(info.patchFrom(fromVersionCode: 1, fromApkSha256: 'ee' * 32), isNull);
    // 没有对应版本的补丁
    expect(info.patchFrom(fromVersionCode: 4, fromApkSha256: 'cc' * 32), isNull);
  });

  test('ApiClient.resolveApiUri 保留 baseUrl 路径前缀', () {
    final client = ApiClient('https://123.207.233.249/music-api/');
    expect(
      client
          .resolveApiUri('/api/v1/app/release/files/app-2.apk')
          .toString(),
      'https://123.207.233.249/music-api/api/v1/app/release/files/app-2.apk',
    );
    expect(
      client.resolveApiUri('https://cdn.example.com/a.apk').toString(),
      'https://cdn.example.com/a.apk',
    );
    client.close();
  });

  test('delta patcher 应用 Go 生成的 MUSICD1 补丁', () {
    final fixtureDir = Directory('test/fixtures/releasediff');
    final tempDir = Directory.systemTemp.createTempSync('music_patch_test_');
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    final outPath = '${tempDir.path}/out.apk';
    final size = applyDeltaSync(
      oldPath: '${fixtureDir.path}/old.bin',
      patchPath: '${fixtureDir.path}/patch.bin',
      outputPath: outPath,
    );
    final expected = File('${fixtureDir.path}/new.bin').readAsBytesSync();
    final actual = File(outPath).readAsBytesSync();
    expect(size, expected.length);
    expect(actual, equals(expected));
  });

  test('delta patcher 跨帧读取任意切分的命令流', () {
    final oldBytes = List<int>.generate(500, (i) => (i * 7 + 3) % 256);
    final literalA = List<int>.generate(90, (i) => (i * 13 + 1) % 256);
    final literalB = List<int>.generate(120, (i) => (i * 17 + 5) % 256);
    final newBytes = <int>[
      ...literalA,
      ...oldBytes.sublist(40, 220),
      ...literalB,
    ];

    final commands = BytesBuilder();
    void writeVarint(int value) {
      var v = value;
      while (v >= 0x80) {
        commands.addByte((v & 0x7f) | 0x80);
        v >>= 7;
      }
      commands.addByte(v);
    }

    commands.addByte(0x02);
    writeVarint(literalA.length);
    commands.add(literalA);
    commands.addByte(0x01);
    writeVarint(40);
    writeVarint(180);
    commands.addByte(0x02);
    writeVarint(literalB.length);
    commands.add(literalB);
    final commandBytes = commands.toBytes();

    // 每帧只放 23 字节原始命令流，故意把 varint 与 literal 切到多帧
    final patchBuilder = BytesBuilder();
    patchBuilder.add(utf8.encode('MUSICD1\n'));
    final header = ByteData(16)
      ..setUint64(0, oldBytes.length, Endian.big)
      ..setUint64(8, newBytes.length, Endian.big);
    patchBuilder.add(header.buffer.asUint8List());
    const frameRaw = 23;
    for (var start = 0; start < commandBytes.length; start += frameRaw) {
      final end = (start + frameRaw) > commandBytes.length
          ? commandBytes.length
          : start + frameRaw;
      final raw = commandBytes.sublist(start, end);
      final compressed = ZLibEncoder(raw: true).convert(raw);
      final frameHeader = ByteData(8)
        ..setUint32(0, compressed.length, Endian.big)
        ..setUint32(4, raw.length, Endian.big);
      patchBuilder.add(frameHeader.buffer.asUint8List());
      patchBuilder.add(compressed);
    }

    final tempDir = Directory.systemTemp.createTempSync('music_patch_frames_');
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    final oldPath = '${tempDir.path}/old.bin';
    final patchPath = '${tempDir.path}/patch.bin';
    final outPath = '${tempDir.path}/new.bin';
    File(oldPath).writeAsBytesSync(oldBytes);
    File(patchPath).writeAsBytesSync(patchBuilder.toBytes());

    final size = applyDeltaSync(
      oldPath: oldPath,
      patchPath: patchPath,
      outputPath: outPath,
    );
    expect(size, newBytes.length);
    expect(File(outPath).readAsBytesSync(), equals(newBytes));
  });

  test('delta patcher 拒绝损坏或不匹配的补丁并清理输出', () {
    final tempDir = Directory.systemTemp.createTempSync('music_patch_bad_');
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    final oldPath = '${tempDir.path}/old.bin';
    final patchPath = '${tempDir.path}/patch.bin';
    final outPath = '${tempDir.path}/new.bin';
    File(oldPath).writeAsBytesSync(List<int>.filled(256, 1));

    // 非法魔数
    File(patchPath).writeAsBytesSync(List<int>.filled(64, 0));
    expect(
      () => applyDeltaSync(oldPath: oldPath, patchPath: patchPath, outputPath: outPath),
      throwsA(isA<AppUpdateException>()),
    );
    expect(File(outPath).existsSync(), isFalse);

    // 旧文件大小不匹配
    final fixtureDir = Directory('test/fixtures/releasediff');
    final truncatedOld = '${tempDir.path}/short.bin';
    File(truncatedOld).writeAsBytesSync(
      File('${fixtureDir.path}/old.bin').readAsBytesSync().sublist(0, 100),
    );
    expect(
      () => applyDeltaSync(
        oldPath: truncatedOld,
        patchPath: '${fixtureDir.path}/patch.bin',
        outputPath: outPath,
      ),
      throwsA(isA<AppUpdateException>()),
    );

    // 截断的补丁
    final truncatedPatch = '${tempDir.path}/truncated.patch';
    final patchBytes = File('${fixtureDir.path}/patch.bin').readAsBytesSync();
    File(truncatedPatch).writeAsBytesSync(patchBytes.sublist(0, patchBytes.length - 5));
    expect(
      () => applyDeltaSync(
        oldPath: '${fixtureDir.path}/old.bin',
        patchPath: truncatedPatch,
        outputPath: outPath,
      ),
      throwsA(isA<AppUpdateException>()),
    );
    expect(File(outPath).existsSync(), isFalse);
  });
}
