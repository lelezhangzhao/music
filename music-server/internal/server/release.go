package server

import (
	"encoding/json"
	"errors"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
)

// releaseFileNamePattern 只允许单级安全文件名，避免路径穿越。
var releaseFileNamePattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)

func (s *Server) appReleaseDir() string {
	if s.cfg != nil && s.cfg.AppReleaseDir != "" {
		return s.cfg.AppReleaseDir
	}
	dbPath := "./data/catalog.db"
	if s.cfg != nil && s.cfg.DBPath != "" {
		dbPath = s.cfg.DBPath
	}
	return filepath.Join(filepath.Dir(dbPath), "app-releases")
}

// handleLatestRelease 返回当前最新 APP 版本清单（apkrelease 工具原子写入 latest.json）。
func (s *Server) handleLatestRelease(w http.ResponseWriter, r *http.Request) {
	path := filepath.Join(s.appReleaseDir(), "latest.json")
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			writeErr(w, http.StatusNotFound, "release_not_found", "暂无可用更新")
			return
		}
		writeErr(w, http.StatusInternalServerError, "release_error", err.Error())
		return
	}
	var doc map[string]any
	if err := json.Unmarshal(data, &doc); err != nil {
		writeErr(w, http.StatusInternalServerError, "release_invalid", "发布清单格式损坏")
		return
	}
	w.Header().Set("Cache-Control", "no-cache")
	writeJSON(w, http.StatusOK, doc)
}

// handleReleaseFile 提供版本化 APK 与差分包下载，http.ServeContent 原生支持 Range。
func (s *Server) handleReleaseFile(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("name")
	if !releaseFileNamePattern.MatchString(name) {
		writeErr(w, http.StatusBadRequest, "bad_request", "invalid file name")
		return
	}
	path := filepath.Join(s.appReleaseDir(), "files", name)
	f, err := os.Open(path)
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			writeErr(w, http.StatusNotFound, "file_not_found", "文件不存在")
			return
		}
		writeErr(w, http.StatusInternalServerError, "release_error", err.Error())
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || info.IsDir() {
		writeErr(w, http.StatusNotFound, "file_not_found", "文件不存在")
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
	http.ServeContent(w, r, name, info.ModTime(), f)
}
