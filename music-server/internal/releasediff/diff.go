// Package releasediff 实现 App 热更新使用的二进制差分算法。
//
// 补丁格式（MUSICD1）：
//   - 8 字节魔数 "MUSICD1\n"
//   - uint64 旧文件长度（大端）
//   - uint64 新文件长度（大端）
//   - 若干个帧：[uint32 压缩长度][uint32 原始长度][raw DEFLATE 数据]
//
// 解压后的指令流由命令组成：
//   - 0x01 copy：varint offset + varint length（从旧文件复制）
//   - 0x02 literal：varint length + 原始字节（写入新内容）
//
// 使用内容定义分块（Gear hash）匹配新旧文件中的相同块，连续复制会合并；
// 指令流按 256KB 原始数据分帧并做 raw DEFLATE 压缩，App 端可逐帧流式解压，
// 无需整体解压到内存，也无需平台原生库。
package releasediff

import (
	"bytes"
	"compress/flate"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/fnv"
	"io"
)

const (
	// Magic 补丁文件魔数。
	Magic = "MUSICD1\n"
	// HeaderSize 补丁文件头长度：8 + 8 + 8。
	HeaderSize = 24

	frameTarget = 256 * 1024
	minChunk    = 2048
	maxChunk    = 32768
	avgMask     = uint64((1 << 13) - 1) // 平均 8KB 一块

	opCopy    = byte(0x01)
	opLiteral = byte(0x02)
)

var gearTable [256]uint64

func init() {
	// 固定种子生成确定性 Gear 表，保证服务端和测试跨次运行一致。
	x := uint64(0x9E3779B97F4A7C15)
	for i := 0; i < 256; i++ {
		x += 0x9E3779B97F4A7C15
		z := x
		z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
		z = (z ^ (z >> 27)) * 0x94D049BB133111EB
		gearTable[i] = z ^ (z >> 31)
	}
}

type oldChunkRef struct {
	offset int
	length int
}

// CreatePatch 生成从 oldData 到 newData 的补丁。
func CreatePatch(oldData, newData []byte) ([]byte, error) {
	oldChunks := make(map[uint64][]oldChunkRef)
	for start := 0; start < len(oldData); {
		end := nextChunk(oldData, start)
		chunk := oldData[start:end]
		key := chunkKey(chunk)
		oldChunks[key] = append(oldChunks[key], oldChunkRef{offset: start, length: len(chunk)})
		start = end
	}

	out := make([]byte, 0, HeaderSize+len(newData)/8+4096)
	out = append(out, Magic...)
	var head [16]byte
	binary.BigEndian.PutUint64(head[0:8], uint64(len(oldData)))
	binary.BigEndian.PutUint64(head[8:16], uint64(len(newData)))
	out = append(out, head[:]...)

	fw := &frameWriter{out: out}

	hasPendingCopy := false
	pendingOld := 0
	pendingLen := 0
	flushPendingCopy := func() error {
		if !hasPendingCopy {
			return nil
		}
		if err := fw.writeCopy(pendingOld, pendingLen); err != nil {
			return err
		}
		hasPendingCopy = false
		pendingOld = 0
		pendingLen = 0
		return nil
	}

	for start := 0; start < len(newData); {
		end := nextChunk(newData, start)
		chunk := newData[start:end]
		var matched *oldChunkRef
		for _, ref := range oldChunks[chunkKey(chunk)] {
			if ref.length == len(chunk) && bytes.Equal(oldData[ref.offset:ref.offset+ref.length], chunk) {
				matched = &ref
				break
			}
		}
		if matched != nil {
			if hasPendingCopy && pendingOld+pendingLen == matched.offset {
				pendingLen += matched.length
			} else {
				if err := flushPendingCopy(); err != nil {
					return nil, err
				}
				hasPendingCopy = true
				pendingOld = matched.offset
				pendingLen = matched.length
			}
		} else {
			if err := flushPendingCopy(); err != nil {
				return nil, err
			}
			if err := fw.writeLiteral(chunk); err != nil {
				return nil, err
			}
		}
		start = end
	}
	if err := flushPendingCopy(); err != nil {
		return nil, err
	}
	final, err := fw.finish()
	if err != nil {
		return nil, err
	}
	return final, nil
}

func nextChunk(data []byte, start int) int {
	limit := start + maxChunk
	if limit > len(data) {
		limit = len(data)
	}
	if limit-start <= minChunk {
		return limit
	}
	var h uint64
	for i := start; i < limit; i++ {
		h = (h << 1) + gearTable[data[i]]
		if i-start+1 >= minChunk && (h&avgMask) == 0 {
			return i + 1
		}
	}
	return limit
}

func chunkKey(data []byte) uint64 {
	h := fnv.New64a()
	_, _ = h.Write(data)
	return h.Sum64()
}

type frameWriter struct {
	out []byte
	buf []byte
}

func (w *frameWriter) writeByte(b byte) {
	w.buf = append(w.buf, b)
}

func (w *frameWriter) writeVarint(v int) {
	u := uint64(v)
	for u >= 0x80 {
		w.buf = append(w.buf, byte(u)|0x80)
		u >>= 7
	}
	w.buf = append(w.buf, byte(u))
}

func (w *frameWriter) writeCopy(offset, length int) error {
	w.writeByte(opCopy)
	w.writeVarint(offset)
	w.writeVarint(length)
	return w.maybeFlush()
}

func (w *frameWriter) writeLiteral(data []byte) error {
	w.writeByte(opLiteral)
	w.writeVarint(len(data))
	const sliceLen = 32 * 1024
	for len(data) > 0 {
		n := len(data)
		if n > sliceLen {
			n = sliceLen
		}
		w.buf = append(w.buf, data[:n]...)
		data = data[n:]
		if err := w.maybeFlush(); err != nil {
			return err
		}
	}
	return w.maybeFlush()
}

func (w *frameWriter) maybeFlush() error {
	if len(w.buf) >= frameTarget {
		return w.flushFrame()
	}
	return nil
}

func (w *frameWriter) flushFrame() error {
	if len(w.buf) == 0 {
		return nil
	}
	raw := w.buf
	var compressed bytes.Buffer
	zw, err := flate.NewWriter(&compressed, flate.DefaultCompression)
	if err != nil {
		return err
	}
	if _, err := zw.Write(raw); err != nil {
		_ = zw.Close()
		return err
	}
	if err := zw.Close(); err != nil {
		return err
	}
	var frameHead [8]byte
	binary.BigEndian.PutUint32(frameHead[0:4], uint32(compressed.Len()))
	binary.BigEndian.PutUint32(frameHead[4:8], uint32(len(raw)))
	w.out = append(w.out, frameHead[:]...)
	w.out = append(w.out, compressed.Bytes()...)
	w.buf = nil
	return nil
}

func (w *frameWriter) finish() ([]byte, error) {
	if err := w.flushFrame(); err != nil {
		return nil, err
	}
	return w.out, nil
}

// ApplyPatch 在内存中应用补丁（用于测试与发布工具自检；App 端在 Dart 中流式实现同一格式）。
func ApplyPatch(oldData, patch []byte) ([]byte, error) {
	if len(patch) < HeaderSize || string(patch[:len(Magic)]) != Magic {
		return nil, errors.New("invalid patch header")
	}
	oldSize := int(binary.BigEndian.Uint64(patch[8:16]))
	newSize := int(binary.BigEndian.Uint64(patch[16:24]))
	if oldSize != len(oldData) {
		return nil, fmt.Errorf("old size mismatch: patch expects %d, got %d", oldSize, len(oldData))
	}
	// 解压所有帧到指令流
	commands := make([]byte, 0, newSize+64)
	pos := HeaderSize
	for pos < len(patch) {
		if pos+8 > len(patch) {
			return nil, errors.New("truncated frame header")
		}
		compLen := int(binary.BigEndian.Uint32(patch[pos : pos+4]))
		rawLen := int(binary.BigEndian.Uint32(patch[pos+4 : pos+8]))
		pos += 8
		if compLen < 0 || rawLen < 0 || rawLen > 4<<20 || pos+compLen > len(patch) {
			return nil, errors.New("invalid frame length")
		}
		fr := flate.NewReader(bytes.NewReader(patch[pos : pos+compLen]))
		raw, err := io.ReadAll(fr)
		_ = fr.Close()
		if err != nil {
			return nil, fmt.Errorf("inflate frame: %w", err)
		}
		if len(raw) != rawLen {
			return nil, fmt.Errorf("frame raw length mismatch: want %d got %d", rawLen, len(raw))
		}
		commands = append(commands, raw...)
		pos += compLen
	}

	out := make([]byte, 0, newSize)
	cursor := 0
	readVarint := func() (int, error) {
		var result uint64
		var shift uint
		for {
			if cursor >= len(commands) {
				return 0, errors.New("truncated command stream")
			}
			b := commands[cursor]
			cursor++
			result |= uint64(b&0x7f) << shift
			if b&0x80 == 0 {
				break
			}
			shift += 7
			if shift > 63 {
				return 0, errors.New("varint overflow")
			}
		}
		if result > uint64(^uint(0)>>1) {
			return 0, errors.New("varint too large")
		}
		return int(result), nil
	}
	for len(out) < newSize {
		if cursor >= len(commands) {
			return nil, errors.New("truncated commands before target size")
		}
		op := commands[cursor]
		cursor++
		switch op {
		case opCopy:
			offset, err := readVarint()
			if err != nil {
				return nil, err
			}
			length, err := readVarint()
			if err != nil {
				return nil, err
			}
			if offset < 0 || length < 0 || offset+length > len(oldData) {
				return nil, errors.New("copy out of range")
			}
			if len(out)+length > newSize {
				return nil, errors.New("copy exceeds target size")
			}
			out = append(out, oldData[offset:offset+length]...)
		case opLiteral:
			length, err := readVarint()
			if err != nil {
				return nil, err
			}
			if length < 0 || cursor+length > len(commands) {
				return nil, errors.New("literal truncated")
			}
			if len(out)+length > newSize {
				return nil, errors.New("literal exceeds target size")
			}
			out = append(out, commands[cursor:cursor+length]...)
			cursor += length
		default:
			return nil, fmt.Errorf("unknown opcode %d", op)
		}
	}
	if len(out) != newSize {
		return nil, errors.New("target size mismatch")
	}
	return out, nil
}

// SHA256Hex 计算字节串的 sha256 十六进制摘要。
func SHA256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return fmt.Sprintf("%x", sum[:])
}
