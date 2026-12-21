package transcode

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"
)

// Handler serves the local transcode control endpoints:
//
//	GET  /transcode/status
//	POST /transcode/prepare
type Handler struct {
	svc *Service
}

func NewHandler(svc *Service) *Handler {
	return &Handler{svc: svc}
}

func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	path := strings.TrimRight(r.URL.Path, "/")
	switch path {
	case "/transcode/status":
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		writeJSON(w, http.StatusOK, h.svc.Status())
	case "/transcode/prepare":
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		h.handlePrepare(w, r)
	default:
		http.NotFound(w, r)
	}
}

type prepareRequest struct {
	ID        string `json:"id"`
	Profile   string `json:"profile"`
	Wait      *bool  `json:"wait"`
	TimeoutMs int    `json:"timeout_ms"`
}

type prepareResponse struct {
	State       string `json:"state"`
	Profile     string `json:"profile"`
	Size        int64  `json:"size,omitempty"`
	Ext         string `json:"ext,omitempty"`
	ContentType string `json:"content_type,omitempty"`
	BitrateKbps int    `json:"bitrate_kbps,omitempty"`
	Cached      bool   `json:"cached"`
	Error       string `json:"error,omitempty"`
}

func (h *Handler) handlePrepare(w http.ResponseWriter, r *http.Request) {
	var req prepareRequest
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024))
	if err := dec.Decode(&req); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	req.ID = strings.TrimSpace(req.ID)
	if req.ID == "" {
		http.Error(w, "id is required", http.StatusBadRequest)
		return
	}
	wait := true
	if req.Wait != nil {
		wait = *req.Wait
	}
	timeout := 8 * time.Second
	if req.TimeoutMs > 0 {
		timeout = time.Duration(req.TimeoutMs) * time.Millisecond
	}
	if timeout > 30*time.Second {
		timeout = 30 * time.Second
	}
	ctx, cancel := context.WithTimeout(r.Context(), timeout)
	defer cancel()
	res, _ := h.svc.Ensure(ctx, req.ID, req.Profile, wait)
	resp := prepareResponse{
		State:       res.State,
		Profile:     res.Profile,
		Size:        res.Size,
		Ext:         res.Ext,
		ContentType: res.ContentType,
		BitrateKbps: res.BitrateKbps,
		Cached:      res.Cached,
	}
	if res.Err != nil {
		resp.Error = res.Err.Error()
	}
	if resp.State == StateFailed && resp.Error == "" {
		resp.Error = "transcode failed"
	}
	writeJSON(w, http.StatusOK, resp)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
