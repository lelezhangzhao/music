package stream

import (
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"music-agent/internal/library"
	"music-agent/internal/transcode"
)

type streamEnv struct {
	handler  *Handler
	lib      *library.Library
	flacID   string
	mp3ID    string
	flacData string
}

func newStreamEnv(t *testing.T, ffmpegScript string) *streamEnv {
	t.Helper()
	libDir := t.TempDir()
	flacData := strings.Repeat("F", 4000)
	if err := os.WriteFile(filepath.Join(libDir, "song.flac"), []byte(flacData), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(libDir, "small.mp3"), []byte(strings.Repeat("M", 500)), 0o644); err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(t.TempDir(), "data", "library.db")
	lib, err := library.Open(libDir, dbPath, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := lib.Scan(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = lib.Close() })

	var flacID, mp3ID string
	for _, tr := range lib.AllTracks() {
		switch strings.ToLower(tr.Ext) {
		case "flac":
			flacID = tr.ID
		case "mp3":
			mp3ID = tr.ID
		}
	}
	if flacID == "" || mp3ID == "" {
		t.Fatalf("missing test tracks: flac=%q mp3=%q", flacID, mp3ID)
	}

	var tc *transcode.Service
	if ffmpegScript != "" {
		ffPath := filepath.Join(t.TempDir(), "ffmpeg")
		if err := os.WriteFile(ffPath, []byte(ffmpegScript), 0o755); err != nil {
			t.Fatal(err)
		}
		tc = transcode.New(lib, transcode.Config{
			Enabled:    true,
			LibraryDir: libDir,
			DBPath:     dbPath,
			Dir:        t.TempDir(),
			FFmpegPath: ffPath,
		})
	}
	return &streamEnv{
		handler:  New(lib, tc),
		lib:      lib,
		flacID:   flacID,
		mp3ID:    mp3ID,
		flacData: flacData,
	}
}

const okFFmpegScript = "#!/bin/sh\nfor last; do :; done\nif [ \"$last\" = \"pipe:1\" ]; then\n  printf 'LOWMP3DATA_0123456789'\nelse\n  printf 'LOWMP3DATA_0123456789' > \"$last\"\nfi\n"
const failFFmpegScript = "#!/bin/sh\nexit 1\n"

func doRequest(h http.Handler, method, target string, headers map[string]string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, target, nil)
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestStreamLowStreamsWhileTranscoding(t *testing.T) {
	const script = "#!/bin/sh\nfor last; do :; done\nif [ \"$last\" = \"pipe:1\" ]; then\n  printf 'FIRSTCHUNK'\n  sleep 1\n  printf 'LASTCHUNK'\nelse\n  printf 'FIRSTCHUNKLASTCHUNK' > \"$last\"\nfi\n"
	env := newStreamEnv(t, script)
	srv := httptest.NewServer(env.handler)
	defer srv.Close()

	req, err := http.NewRequest(http.MethodGet, srv.URL+"/stream/"+env.flacID, nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("X-Stream-Mode", "relay")
	req.Header.Set("X-Stream-Quality", "low")
	start := time.Now()
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("code = %d", resp.StatusCode)
	}
	if got := resp.Header.Get("X-Stream-Variant"); got != "low" {
		t.Fatalf("variant = %q, want low", got)
	}
	if got := resp.Header.Get("Content-Length"); got != "" {
		t.Fatalf("streaming low should not set Content-Length, got %q", got)
	}

	first := make([]byte, len("FIRSTCHUNK"))
	if _, err := io.ReadFull(resp.Body, first); err != nil {
		t.Fatal(err)
	}
	firstAt := time.Since(start)
	if string(first) != "FIRSTCHUNK" {
		t.Fatalf("first chunk = %q", first)
	}
	if firstAt > 700*time.Millisecond {
		t.Fatalf("first chunk arrived after %v, want before transcode finished", firstAt)
	}
	rest, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	if string(rest) != "LASTCHUNK" {
		t.Fatalf("rest = %q", rest)
	}
	if total := time.Since(start); total < 900*time.Millisecond {
		t.Fatalf("total %v should include transcode time", total)
	}

	// 转码完成后已落盘：后续 Range 请求命中缓存并返回精确总长度。
	rec := doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, map[string]string{
		"X-Stream-Mode":    "relay",
		"X-Stream-Quality": "low",
		"Range":            "bytes=0-4",
	})
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("range code = %d, want 206", rec.Code)
	}
	if rec.Body.String() != "FIRST" {
		t.Fatalf("range body = %q, want FIRST", rec.Body.String())
	}
}

func TestStreamOrigDefault(t *testing.T) {
	env := newStreamEnv(t, okFFmpegScript)
	rec := doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("code = %d", rec.Code)
	}
	if got := rec.Header().Get("X-Stream-Variant"); got != "orig" {
		t.Fatalf("X-Stream-Variant = %q, want orig", got)
	}
	if got := rec.Header().Get("Content-Type"); got != "audio/flac" {
		t.Fatalf("Content-Type = %q, want audio/flac", got)
	}
	if rec.Body.String() != env.flacData {
		t.Fatalf("body length = %d, want %d", rec.Body.Len(), len(env.flacData))
	}
	if got := rec.Header().Get("Accept-Ranges"); got != "bytes" {
		t.Fatalf("Accept-Ranges = %q", got)
	}
	if etag := rec.Header().Get("ETag"); !strings.HasPrefix(etag, `"`) || strings.HasSuffix(etag, `-low"`) {
		t.Fatalf("ETag = %q, want orig etag", etag)
	}
	if rec.Header().Get("X-Stream-Bitrate") == "" {
		t.Fatal("missing X-Stream-Bitrate")
	}
}

func TestStreamRangeOrig(t *testing.T) {
	env := newStreamEnv(t, okFFmpegScript)
	rec := doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, map[string]string{
		"Range": "bytes=0-99",
	})
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("code = %d, want 206", rec.Code)
	}
	if rec.Body.Len() != 100 {
		t.Fatalf("body length = %d, want 100", rec.Body.Len())
	}
	if got := rec.Header().Get("Content-Range"); got != "bytes 0-99/4000" {
		t.Fatalf("Content-Range = %q", got)
	}
	if got := rec.Header().Get("X-Stream-Variant"); got != "orig" {
		t.Fatalf("X-Stream-Variant = %q, want orig", got)
	}
}

func TestStreamRelayAutoServesLow(t *testing.T) {
	env := newStreamEnv(t, okFFmpegScript)
	rec := doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, map[string]string{
		"X-Stream-Mode":    "relay",
		"X-Stream-Quality": "auto",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("code = %d", rec.Code)
	}
	if got := rec.Header().Get("X-Stream-Variant"); got != "low" {
		t.Fatalf("X-Stream-Variant = %q, want low", got)
	}
	if got := rec.Header().Get("Content-Type"); got != "audio/mpeg" {
		t.Fatalf("Content-Type = %q, want audio/mpeg", got)
	}
	if rec.Body.String() != "LOWMP3DATA_0123456789" {
		t.Fatalf("body = %q", rec.Body.String())
	}
	if got := rec.Header().Get("X-Stream-Bitrate"); got != "128000" {
		t.Fatalf("X-Stream-Bitrate = %q, want 128000", got)
	}
	if etag := rec.Header().Get("ETag"); !strings.HasSuffix(etag, `-low"`) {
		t.Fatalf("ETag = %q, want -low suffix", etag)
	}

	// Range against the low variant must return correct total length (21 bytes).
	rec = doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, map[string]string{
		"X-Stream-Mode":    "relay",
		"X-Stream-Quality": "low",
		"Range":            "bytes=0-9",
	})
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("range low code = %d, want 206", rec.Code)
	}
	if got := rec.Header().Get("Content-Range"); got != "bytes 0-9/21" {
		t.Fatalf("Content-Range = %q, want bytes 0-9/21", got)
	}
	if rec.Header().Get("Content-Type") != "audio/mpeg" {
		t.Fatalf("range low Content-Type = %q", rec.Header().Get("Content-Type"))
	}
	if rec.Body.String() != "LOWMP3DATA" {
		t.Fatalf("range low body = %q", rec.Body.String())
	}
}

func TestStreamExplicitLowOnDirect(t *testing.T) {
	env := newStreamEnv(t, okFFmpegScript)
	rec := doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, map[string]string{
		"X-Stream-Mode":    "direct",
		"X-Stream-Quality": "low",
	})
	if rec.Header().Get("X-Stream-Variant") != "low" {
		t.Fatalf("variant = %q, want low", rec.Header().Get("X-Stream-Variant"))
	}
}

func TestStreamOrigOnRelay(t *testing.T) {
	env := newStreamEnv(t, okFFmpegScript)
	rec := doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, map[string]string{
		"X-Stream-Mode":    "relay",
		"X-Stream-Quality": "orig",
	})
	if rec.Header().Get("X-Stream-Variant") != "orig" {
		t.Fatalf("variant = %q, want orig", rec.Header().Get("X-Stream-Variant"))
	}
	if rec.Header().Get("Content-Type") != "audio/flac" {
		t.Fatalf("Content-Type = %q", rec.Header().Get("Content-Type"))
	}
}

func TestStreamNilTranscodeFallsBackOrig(t *testing.T) {
	env := newStreamEnv(t, "")
	rec := doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, map[string]string{
		"X-Stream-Mode":    "relay",
		"X-Stream-Quality": "low",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("code = %d", rec.Code)
	}
	if rec.Header().Get("X-Stream-Variant") != "orig" {
		t.Fatalf("variant = %q, want orig", rec.Header().Get("X-Stream-Variant"))
	}
	if rec.Body.String() != env.flacData {
		t.Fatal("should serve original payload")
	}
}

func TestStreamTranscodeFailureFallsBackOrig(t *testing.T) {
	env := newStreamEnv(t, failFFmpegScript)
	rec := doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, map[string]string{
		"X-Stream-Mode":    "relay",
		"X-Stream-Quality": "low",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("code = %d", rec.Code)
	}
	if rec.Header().Get("X-Stream-Variant") != "orig" {
		t.Fatalf("variant = %q, want orig", rec.Header().Get("X-Stream-Variant"))
	}
	if rec.Header().Get("Content-Type") != "audio/flac" {
		t.Fatalf("Content-Type = %q", rec.Header().Get("Content-Type"))
	}
	if rec.Body.String() != env.flacData {
		t.Fatal("should serve original payload on transcode failure")
	}
}

func TestStreamLowNotNeededMp3StaysOrig(t *testing.T) {
	env := newStreamEnv(t, okFFmpegScript)
	rec := doRequest(env.handler, http.MethodGet, "/stream/"+env.mp3ID, map[string]string{
		"X-Stream-Mode":    "relay",
		"X-Stream-Quality": "low",
	})
	if rec.Header().Get("X-Stream-Variant") != "orig" {
		t.Fatalf("variant = %q, want orig for low-bitrate mp3", rec.Header().Get("X-Stream-Variant"))
	}
	if rec.Header().Get("Content-Type") != "audio/mpeg" {
		t.Fatalf("Content-Type = %q", rec.Header().Get("Content-Type"))
	}
}

func TestStreamHeadAndConditionalLow(t *testing.T) {
	env := newStreamEnv(t, okFFmpegScript)
	headers := map[string]string{
		"X-Stream-Mode":    "relay",
		"X-Stream-Quality": "auto",
	}
	rec := doRequest(env.handler, http.MethodHead, "/stream/"+env.flacID, headers)
	if rec.Code != http.StatusOK {
		t.Fatalf("HEAD code = %d", rec.Code)
	}
	if rec.Body.Len() != 0 {
		t.Fatalf("HEAD body length = %d, want 0", rec.Body.Len())
	}
	if rec.Header().Get("X-Stream-Variant") != "low" {
		t.Fatalf("HEAD variant = %q, want low", rec.Header().Get("X-Stream-Variant"))
	}
	etag := rec.Header().Get("ETag")
	headers["If-None-Match"] = etag
	rec = doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, headers)
	if rec.Code != http.StatusNotModified {
		t.Fatalf("If-None-Match low code = %d, want 304", rec.Code)
	}
	// Orig ETag must differ from low ETag so conditional requests do not mix variants.
	headers["X-Stream-Quality"] = "orig"
	rec = doRequest(env.handler, http.MethodGet, "/stream/"+env.flacID, headers)
	if rec.Code != http.StatusOK {
		t.Fatalf("orig with low etag code = %d, want 200", rec.Code)
	}
	if rec.Header().Get("ETag") == etag {
		t.Fatal("orig ETag should differ from low ETag")
	}
}

func TestStreamMethodAndMissing(t *testing.T) {
	env := newStreamEnv(t, okFFmpegScript)
	rec := doRequest(env.handler, http.MethodPost, "/stream/"+env.flacID, nil)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST code = %d, want 405", rec.Code)
	}
	rec = doRequest(env.handler, http.MethodGet, "/stream/missing-id", nil)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("missing code = %d, want 404", rec.Code)
	}
	rec = doRequest(env.handler, http.MethodGet, "/stream/a/b", nil)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("nested path code = %d, want 404", rec.Code)
	}
}
