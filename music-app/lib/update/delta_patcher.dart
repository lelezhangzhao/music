import 'dart:io';
import 'dart:typed_data';

import '../models/app_release.dart';

/// MUSICD1 差分补丁的 Dart 流式解码实现（与 music-server/internal/releasediff 对应）。
///
/// 格式：
///   - 8 字节魔数 "MUSICD1\n"
///   - uint64 大端旧文件长度
///   - uint64 大端新文件长度
///   - 若干帧：[uint32 大端压缩长度][uint32 大端原始长度][raw DEFLATE 数据]
///
/// 解压后的指令流：
///   - 0x01 copy：varint offset + varint length（从旧文件复制）
///   - 0x02 literal：varint length + 原始字节
///
/// 帧之间逻辑上连续，单条 literal 的数据可能跨帧；此处按连续字节流读取。
int applyDeltaSync({
  required String oldPath,
  required String patchPath,
  required String outputPath,
}) {
  final oldFile = File(oldPath);
  final patchFile = File(patchPath);
  final outFile = File(outputPath);
  if (!oldFile.existsSync()) {
    throw AppUpdateException('找不到当前版本的安装包');
  }
  if (!patchFile.existsSync()) {
    throw AppUpdateException('找不到差分补丁文件');
  }
  final oldSize = oldFile.lengthSync();
  final patchLength = patchFile.lengthSync();
  if (patchLength < _headerSize) {
    throw AppUpdateException('差分补丁文件损坏');
  }

  RandomAccessFile? oldRaf;
  RandomAccessFile? outRaf;
  final patchRaf = patchFile.openSync(mode: FileMode.read);
  try {
    final header = patchRaf.readSync(_headerSize);
    if (header.length < _headerSize) {
      throw AppUpdateException('差分补丁文件头不完整');
    }
    for (var i = 0; i < _magic.length; i++) {
      if (header[i] != _magic.codeUnitAt(i)) {
        throw AppUpdateException('差分补丁格式不正确');
      }
    }
    final headerView = ByteData.sublistView(header);
    final expectOldSize = headerView.getUint64(8, Endian.big);
    final expectNewSize = headerView.getUint64(16, Endian.big);
    if (expectOldSize != oldSize) {
      throw AppUpdateException('当前安装包与差分补丁不匹配');
    }
    if (expectNewSize <= 0 || expectNewSize > (1 << 34)) {
      throw AppUpdateException('差分补丁目标大小异常');
    }

    if (outFile.existsSync()) outFile.deleteSync();
    outFile.parent.createSync(recursive: true);
    oldRaf = oldFile.openSync(mode: FileMode.read);
    outRaf = outFile.openSync(mode: FileMode.write);

    final reader = _CommandStream(patchRaf, patchLength, _headerSize);
    final copyBuffer = Uint8List(64 * 1024);
    var written = 0;

    void writeFromOld(int offset, int length) {
      var position = offset;
      var remaining = length;
      while (remaining > 0) {
        final chunk = remaining < copyBuffer.length ? remaining : copyBuffer.length;
        oldRaf!.setPositionSync(position);
        final read = oldRaf.readIntoSync(copyBuffer, 0, chunk);
        if (read != chunk) {
          throw AppUpdateException('读取当前安装包失败');
        }
        outRaf!.writeFromSync(copyBuffer, 0, chunk);
        position += chunk;
        remaining -= chunk;
      }
    }

    while (written < expectNewSize) {
      final op = reader.readByte();
      if (op == _opCopy) {
        final offset = reader.readVarint();
        final length = reader.readVarint();
        if (offset < 0 || length < 0 || offset + length > oldSize) {
          throw AppUpdateException('差分补丁复制范围非法');
        }
        if (written + length > expectNewSize) {
          throw AppUpdateException('差分补丁输出超出预期大小');
        }
        if (length > 0) {
          writeFromOld(offset, length);
          written += length;
        }
      } else if (op == _opLiteral) {
        final length = reader.readVarint();
        if (length < 0) {
          throw AppUpdateException('差分补丁字面量长度非法');
        }
        if (written + length > expectNewSize) {
          throw AppUpdateException('差分补丁输出超出预期大小');
        }
        var remaining = length;
        while (remaining > 0) {
          final chunk = reader.readChunk(remaining);
          outRaf.writeFromSync(chunk, 0, chunk.length);
          written += chunk.length;
          remaining -= chunk.length;
        }
      } else {
        throw AppUpdateException('差分补丁包含未知指令：$op');
      }
    }
    if (written != expectNewSize) {
      throw AppUpdateException('差分补丁输出大小不一致');
    }
    outRaf.flushSync();
    outRaf.closeSync();
    outRaf = null;
    if (outFile.lengthSync() != expectNewSize) {
      throw AppUpdateException('差分补丁输出大小不一致');
    }
    return expectNewSize;
  } catch (e) {
    try {
      outRaf?.closeSync();
    } catch (_) {}
    outRaf = null;
    try {
      if (outFile.existsSync()) outFile.deleteSync();
    } catch (_) {}
    if (e is AppUpdateException) rethrow;
    throw AppUpdateException('应用差分补丁失败：$e');
  } finally {
    try {
      patchRaf.closeSync();
    } catch (_) {}
    try {
      oldRaf?.closeSync();
    } catch (_) {}
  }
}

const _magic = 'MUSICD1\n';
const _headerSize = 24;
const _opCopy = 0x01;
const _opLiteral = 0x02;
const _maxFrameRaw = 4 * 1024 * 1024;

/// 把分帧压缩的指令流包装成逻辑上连续的字节读取器。
class _CommandStream {
  _CommandStream(this._file, this._fileLength, this._patchPos);

  final RandomAccessFile _file;
  final int _fileLength;
  int _patchPos;

  Uint8List _buffer = Uint8List(0);
  int _cursor = 0;

  void _loadFrame() {
    if (_patchPos + 8 > _fileLength) {
      throw AppUpdateException('差分补丁命令流不完整');
    }
    _file.setPositionSync(_patchPos);
    final head = _file.readSync(8);
    if (head.length != 8) {
      throw AppUpdateException('差分补丁帧头不完整');
    }
    final view = ByteData.sublistView(head);
    final compLen = view.getUint32(0, Endian.big);
    final rawLen = view.getUint32(4, Endian.big);
    if (compLen <= 0 ||
        rawLen <= 0 ||
        rawLen > _maxFrameRaw ||
        _patchPos + 8 + compLen > _fileLength) {
      throw AppUpdateException('差分补丁帧长度非法');
    }
    _file.setPositionSync(_patchPos + 8);
    final compressed = _file.readSync(compLen);
    if (compressed.length != compLen) {
      throw AppUpdateException('差分补丁数据不完整');
    }
    _patchPos += 8 + compLen;
    Uint8List raw;
    try {
      raw = Uint8List.fromList(ZLibDecoder(raw: true).convert(compressed));
    } catch (_) {
      throw AppUpdateException('差分补丁解压失败');
    }
    if (raw.length != rawLen) {
      throw AppUpdateException('差分补丁帧解压大小不一致');
    }
    _buffer = raw;
    _cursor = 0;
  }

  int readByte() {
    while (_cursor >= _buffer.length) {
      _loadFrame();
    }
    return _buffer[_cursor++];
  }

  int readVarint() {
    var result = 0;
    var shift = 0;
    for (var i = 0; i < 10; i++) {
      final byte = readByte();
      result |= (byte & 0x7f) << shift;
      if ((byte & 0x80) == 0) {
        if (result < 0) {
          throw AppUpdateException('差分补丁变长整数溢出');
        }
        return result;
      }
      shift += 7;
      if (shift > 63) {
        throw AppUpdateException('差分补丁变长整数过长');
      }
    }
    throw AppUpdateException('差分补丁变长整数过长');
  }

  Uint8List readChunk(int maxBytes) {
    while (_cursor >= _buffer.length) {
      _loadFrame();
    }
    final available = _buffer.length - _cursor;
    final count = available < maxBytes ? available : maxBytes;
    final chunk = Uint8List.sublistView(_buffer, _cursor, _cursor + count);
    _cursor += count;
    return chunk;
  }
}
