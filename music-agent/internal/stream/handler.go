package stream

import (
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	"music-agent/internal/library"
	"music-agent/internal/model"
)

var ErrNotFound = errors.New("track not found")

type Handler struct {
	lib *library.Library
}

func New(lib *library.Library) *Handler {
	return &Handler{lib: lib}
}

// ServeHTTP handles GET/HEAD /stream/{track_id} with full Range support.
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
	f, err := os.Open(absPath)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer f.Close()

	ctype := contentType(track.Ext)
	etag := fmt.Sprintf(`"%s-%d-%d"`, track.ID, track.Mtime, track.Size)
	w.Header().Set("Content-Type", ctype)
	w.Header().Set("Accept-Ranges", "bytes")
	w.Header().Set("ETag", etag)
	w.Header().Set("Cache-Control", "private, max-age=3600")
	if r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	http.ServeContent(w, r, "", time.Unix(track.Mtime, 0), f)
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
