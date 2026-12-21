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
		ctx, cancel := context.WithTimeout(r.Context(), 8*time.Second)
		res, _ := h.tc.Ensure(ctx, id, transcode.ProfileLow, true)
		cancel()
		if res.State == transcode.StateReady && res.Path != "" {
			variant = "low"
			filePath = res.Path
			ctype = res.ContentType
			bitrate = res.BitrateKbps * 1000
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
