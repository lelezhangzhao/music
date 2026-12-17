package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"music-server/internal/config"
)

func newReleaseTestServer(t *testing.T) (*Server, string) {
	t.Helper()
	dir := t.TempDir()
	cfg := &config.Config{
		DBPath:        filepath.Join(dir, "catalog.db"),
		AppReleaseDir: filepath.Join(dir, "releases"),
	}
	return &Server{cfg: cfg}, cfg.AppReleaseDir
}

func TestReleaseLatestNotFound(t *testing.T) {
	s, _ := newReleaseTestServer(t)
	req := httptest.NewRequest(http.MethodGet, "/api/v1/app/release/latest", nil)
	rr := httptest.NewRecorder()
	s.handleLatestRelease(rr, req)
	if rr.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", rr.Code)
	}
}

func TestReleaseLatestAndFileWithRange(t *testing.T) {
	s, dir := newReleaseTestServer(t)
	if err := os.MkdirAll(filepath.Join(dir, "files"), 0o755); err != nil {
		t.Fatal(err)
	}
	payload := []byte("0123456789abcdef")
	if err := os.WriteFile(filepath.Join(dir, "files", "app-2.apk"), payload, 0o644); err != nil {
		t.Fatal(err)
	}
	manifest := map[string]any{
		"package_name": "com.localmusic.music_app",
		"version_code": 2,
		"version_name": "0.2.0",
		"apk_url":      "/api/v1/app/release/files/app-2.apk",
		"patches":      []any{},
	}
	raw, _ := json.Marshal(manifest)
	if err := os.WriteFile(filepath.Join(dir, "latest.json"), raw, 0o644); err != nil {
		t.Fatal(err)
	}

	req := httptest.NewRequest(http.MethodGet, "/api/v1/app/release/latest", nil)
	rr := httptest.NewRecorder()
	s.handleLatestRelease(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("latest status = %d", rr.Code)
	}
	var got map[string]any
	if err := json.Unmarshal(rr.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got["version_code"].(float64) != 2 {
		t.Fatalf("version_code = %v", got["version_code"])
	}

	// 完整下载
	req = httptest.NewRequest(http.MethodGet, "/api/v1/app/release/files/app-2.apk", nil)
	req.SetPathValue("name", "app-2.apk")
	rr = httptest.NewRecorder()
	s.handleReleaseFile(rr, req)
	if rr.Code != http.StatusOK || rr.Body.String() != string(payload) {
		t.Fatalf("file status=%d body=%q", rr.Code, rr.Body.String())
	}
	if rr.Header().Get("Accept-Ranges") != "bytes" {
		t.Fatalf("Accept-Ranges = %q", rr.Header().Get("Accept-Ranges"))
	}

	// Range 断点续传响应
	req = httptest.NewRequest(http.MethodGet, "/api/v1/app/release/files/app-2.apk", nil)
	req.SetPathValue("name", "app-2.apk")
	req.Header.Set("Range", "bytes=4-7")
	rr = httptest.NewRecorder()
	s.handleReleaseFile(rr, req)
	if rr.Code != http.StatusPartialContent {
		t.Fatalf("range status = %d, want 206", rr.Code)
	}
	if rr.Body.String() != "4567" {
		t.Fatalf("range body = %q", rr.Body.String())
	}

	// 非法文件名
	req = httptest.NewRequest(http.MethodGet, "/api/v1/app/release/files/..%2fsecret", nil)
	req.SetPathValue("name", "../secret")
	rr = httptest.NewRecorder()
	s.handleReleaseFile(rr, req)
	if rr.Code != http.StatusBadRequest {
		t.Fatalf("invalid name status = %d, want 400", rr.Code)
	}

	// 不存在的文件
	req = httptest.NewRequest(http.MethodGet, "/api/v1/app/release/files/app-9.apk", nil)
	req.SetPathValue("name", "app-9.apk")
	rr = httptest.NewRecorder()
	s.handleReleaseFile(rr, req)
	if rr.Code != http.StatusNotFound || !strings.Contains(rr.Body.String(), "file_not_found") {
		t.Fatalf("missing file status = %d body=%s", rr.Code, rr.Body.String())
	}
}
