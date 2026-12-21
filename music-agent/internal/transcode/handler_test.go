package transcode

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestHandlerStatusAndPrepare(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0")
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	h := NewHandler(svc)

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/transcode/status", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("status code = %d", rec.Code)
	}
	var st Status
	if err := json.Unmarshal(rec.Body.Bytes(), &st); err != nil {
		t.Fatalf("decode status: %v", err)
	}
	if !st.Enabled || !st.Available || len(st.Profiles) != 1 {
		t.Fatalf("status = %+v", st)
	}

	body := []byte(`{"id":"` + track.ID + `","profile":"low","wait":true,"timeout_ms":8000}`)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/transcode/prepare", bytes.NewReader(body)))
	if rec.Code != http.StatusOK {
		t.Fatalf("prepare code = %d body=%s", rec.Code, rec.Body.String())
	}
	var resp prepareResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode prepare: %v body=%s", err, rec.Body.String())
	}
	if resp.State != StateReady || resp.Ext != "mp3" || resp.ContentType != "audio/mpeg" || resp.Size <= 0 {
		t.Fatalf("prepare resp = %+v", resp)
	}

	// Unknown path -> 404 (old-app compatibility relies on this).
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/transcode/nope", nil))
	if rec.Code != http.StatusNotFound {
		t.Fatalf("unknown path code = %d, want 404", rec.Code)
	}

	// Method guards.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/transcode/status", nil))
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST status code = %d, want 405", rec.Code)
	}
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/transcode/prepare", nil))
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("GET prepare code = %d, want 405", rec.Code)
	}

	// Missing id -> 400.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/transcode/prepare", strings.NewReader(`{"profile":"low"}`)))
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("missing id code = %d, want 400", rec.Code)
	}

	// Invalid JSON -> 400.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/transcode/prepare", strings.NewReader(`{bad`)))
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("bad json code = %d, want 400", rec.Code)
	}

	// Unknown track -> 200 with failed state.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/transcode/prepare", strings.NewReader(`{"id":"missing","wait":true}`)))
	if rec.Code != http.StatusOK {
		t.Fatalf("unknown track code = %d, want 200", rec.Code)
	}
	var failed prepareResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &failed); err != nil {
		t.Fatalf("decode failed resp: %v", err)
	}
	if failed.State != StateFailed || failed.Error == "" {
		t.Fatalf("unknown track resp = %+v", failed)
	}
}

func TestHandlerNoFFmpegReturnsUnsupported(t *testing.T) {
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, "/nonexistent/ffmpeg", nil)
	h := NewHandler(svc)
	body := `{"id":"` + track.ID + `","profile":"low","wait":true}`
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/transcode/prepare", strings.NewReader(body)))
	if rec.Code != http.StatusOK {
		t.Fatalf("code = %d", rec.Code)
	}
	var resp prepareResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.State != StateUnsupported {
		t.Fatalf("state = %q, want unsupported", resp.State)
	}
}
