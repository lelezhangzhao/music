package tunnel

import (
	"encoding/binary"
	"errors"
)

// DataChannel messages use two kinds of frames:
//   - Text JSON messages (Message) for request/response headers and control.
//   - Binary data frames: [stream_id uint32 BE][frame_type byte][payload].
const (
	FrameData byte = 0x01
	MaxChunk       = 16 * 1024
)

type Message struct {
	Type    string            `json:"type"` // req, resp, end, error, cancel
	Stream  uint32            `json:"stream"`
	Method  string            `json:"method,omitempty"`
	Path    string            `json:"path,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
	Status  int               `json:"status,omitempty"`
	Message string            `json:"message,omitempty"`
}

func EncodeData(stream uint32, payload []byte) []byte {
	buf := make([]byte, 5+len(payload))
	binary.BigEndian.PutUint32(buf[:4], stream)
	buf[4] = FrameData
	copy(buf[5:], payload)
	return buf
}

func DecodeBinary(data []byte) (stream uint32, frameType byte, payload []byte, err error) {
	if len(data) < 5 {
		return 0, 0, nil, errors.New("binary frame too short")
	}
	stream = binary.BigEndian.Uint32(data[:4])
	frameType = data[4]
	payload = data[5:]
	return stream, frameType, payload, nil
}
