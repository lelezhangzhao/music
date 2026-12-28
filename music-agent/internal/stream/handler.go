package stream

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"music-agent/internal/library"
	"music-agent/internal/model"
	"music-agent/internal/transcode"
)

var ErrNotFound = errors.New("track not found")

type Handler struct {
	lib *library.Library
	tc  *transcode.Service
}

func New(lib *library.Library, tc *transcode.Service) *Handler {
	return &Handler{lib: lib, tc: tc}
}

// ServeHTTP handles GET/HEAD /stream/{track_id} with full Range support.
// Quality negotiation: `X-Stream-Quality: low` (or `auto` + `X-Stream-Mode: relay`)
// serves the cached low-bitrate variant when available, otherwise falls back to
// the original file transparently.
func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !strings.HasPrefix(r.URL.Path, "/stream/") {
		http.NotFound(w, r)
		return
	}
	id := strings.TrimPrefix(r.URL.Path, "/stream/")
	if id == "" || strings.Contains(id, "/") {
		http.NotFound(w, r)
		return
	}
	track, absPath, err := h.lib.Open(id)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			http.NotFound(w, r)
			return
		}
		http.Error(w, "track unavailable", http.StatusNotFound)
		return
	}

	mode := strings.ToLower(strings.TrimSpace(r.Header.Get("X-Stream-Mode")))
	quality := strings.ToLower(strings.TrimSpace(r.Header.Get("X-Stream-Quality")))
	wantLow := quality == "low" || (quality == "auto" && mode == "relay")

	variant := "orig"
	filePath := absPath
	ctype := contentType(track.Ext)
	bitrate := bitrateOf(variant, track)
	if wantLow && h.tc != nil && h.tc.Available() && h.tc.NeedsLow(track) {
		if res, ok := h.tc.LookupLow(track); ok {
			// 已缓存：直接按文件提供，保留完整 Range/seek 能力。
			variant = "low"
			filePath = res.Path
			ctype = res.ContentType
			bitrate = res.BitrateKbps * 1000
		} else if canStreamLow(r) {
			// 未缓存且为整段起播请求：边转码边传输，不再等待整首转码完成。
			if h.serveLowStream(w, r, track, absPath) {
				return
			}
			// 流式转码未能启动（ffmpeg 不可用/立即失败）时回退原文件。
		} else if wait := lowWaitTimeout(r); wait > 0 {
			// HEAD / 非零起点 Range（seek 或分片缓存下载）：等待整首转码完成
			// （若正在流式转码则等待其落盘），超时后回退原文件。
			ctx, cancel := context.WithTimeout(r.Context(), wait)
			res, _ := h.tc.Ensure(ctx, id, transcode.ProfileLow, true)
			cancel()
			if res.State == transcode.StateReady && res.Path != "" {
				variant = "low"
				filePath = res.Path
				ctype = res.ContentType
				bitrate = res.BitrateKbps * 1000
			}
		}
	}

	f, err := os.Open(filePath)
	if err != nil && variant == "low" {
		// Variant disappeared between Ensure and open: fall back to original.
		variant = "orig"
		filePath = absPath
		ctype = contentType(track.Ext)
		bitrate = bitrateOf(variant, track)
		f, err = os.Open(filePath)
	}
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer f.Close()

	etagBody := fmt.Sprintf("%s-%d-%d", track.ID, track.Mtime, track.Size)
	if variant == "low" {
		etagBody += "-low"
	}
	etag := `"` + etagBody + `"`
	w.Header().Set("Content-Type", ctype)
	w.Header().Set("Accept-Ranges", "bytes")
	w.Header().Set("ETag", etag)
	w.Header().Set("Cache-Control", "private, max-age=3600")
	w.Header().Set("X-Stream-Variant", variant)
	w.Header().Set("X-Stream-Bitrate", strconv.Itoa(bitrate))
	if r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	http.ServeContent(w, r, "", time.Unix(track.Mtime, 0), f)
}

// canStreamLow reports whether the request can be answered by streaming the
// low variant from its beginning. 只接受 GET 且未携带 priority 头（App 后台
// 分片缓存下载会带 priority，需要精确 Content-Range，走整首等待路径）的请求，
// 并且 Range 为空或从 0 开始；seek 到中间的 Range 走整首等待路径。
func canStreamLow(r *http.Request) bool {
	if r.Method != http.MethodGet {
		return false
	}
	if strings.TrimSpace(r.Header.Get("priority")) != "" {
		return false
	}
	rng := strings.ToLower(strings.TrimSpace(r.Header.Get("Range")))
	return rng == "" || strings.HasPrefix(rng, "bytes=0-")
}

// lowWaitTimeout 是整首转码等待上限：分片缓存下载需要精确长度，给足时间；
// HEAD 保持旧行为；其余为 0（不等待）。
func lowWaitTimeout(r *http.Request) time.Duration {
	if r.Method == http.MethodHead {
		return 8 * time.Second
	}
	if strings.TrimSpace(r.Header.Get("Range")) != "" {
		return 20 * time.Second
	}
	return 0
}

// serveLowStream 启动流式转码并把输出随产随发。返回 true 表示响应已处理；
// 返回 false 表示尚未写出响应头，可回退到原文件。
func (h *Handler) serveLowStream(w http.ResponseWriter, r *http.Request, track *model.Track, absPath string) bool {
	etag := fmt.Sprintf(`"%s-%d-%d-low"`, track.ID, track.Mtime, track.Size)
	if r.Header.Get("If-None-Match") == etag {
		w.Header().Set("ETag", etag)
		w.WriteHeader(http.StatusNotModified)
		return true
	}

	stream, err := h.tc.OpenLowStream(r.Context(), track, absPath)
	if err != nil {
		return false
	}
	defer stream.Close()

	// 客户端断开（取消/切歌）时立即终止转码，避免白跑。
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		select {
		case <-r.Context().Done():
			_ = stream.Close()
		case <-stop:
		}
	}()

	buf := make([]byte, 16*1024)
	n, rerr := stream.Read(buf)
	if n <= 0 {
		if r.Context().Err() != nil {
			return true
		}
		// 尚未写出响应头：回退原文件。
		return false
	}

	prof := h.tc.LowProfile()
	w.Header().Set("Content-Type", prof.ContentType)
	w.Header().Set("ETag", etag)
	w.Header().Set("Cache-Control", "private, max-age=3600")
	w.Header().Set("Accept-Ranges", "none")
	w.Header().Set("X-Stream-Variant", "low")
	w.Header().Set("X-Stream-Bitrate", strconv.Itoa(prof.BitrateKbps*1000))
	w.WriteHeader(http.StatusOK)

	flusher, _ := w.(http.Flusher)
	writeChunk := func(p []byte) bool {
		if _, werr := w.Write(p); werr != nil {
			return false
		}
		if flusher != nil {
			flusher.Flush()
		}
		return true
	}
	if !writeChunk(buf[:n]) || rerr != nil {
		return true
	}
	for {
		n, rerr = stream.Read(buf)
		if n > 0 && !writeChunk(buf[:n]) {
			return true
		}
		if rerr != nil {
			return true
		}
	}
}

func bitrateOf(variant string, track *model.Track) int {
	if variant == "low" {
		return 128000
	}
	if track != nil && track.Duration > 0 && track.Size > 0 {
		return int(float64(track.Size) * 8 / track.Duration)
	}
	return 0
}

func contentType(ext string) string {
	switch strings.ToLower(strings.TrimPrefix(ext, ".")) {
	case "mp3":
		return "audio/mpeg"
	case "flac":
		return "audio/flac"
	case "wav":
		return "audio/wav"
	case "aac":
		return "audio/aac"
	case "m4a":
		return "audio/mp4"
	case "ogg":
		return "audio/ogg"
	default:
		return "application/octet-stream"
	}
}

// Ensure model is referenced for future headers/metadata helpers.
var _ = model.Track{}
