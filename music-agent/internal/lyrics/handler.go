package lyrics

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const (
	maxManualBody = 512 * 1024
	maxBatchBody  = 64 * 1024
	maxBatchIDs   = 100
)

// Handler serves the agent's HTTP lyrics API, reachable both locally and over
// the WebRTC tunnel:
//
//	GET    /lyrics/{id}[?refresh=1]   ETag / If-None-Match (304)
//	PUT    /lyrics/{id}               manual import (LRC or plain text / JSON)
//	DELETE /lyrics/{id}               clear override and refetch
//	POST   /lyrics/batch              {"ids":[...]} -> {"items":{...}}
//	GET    /lyrics/stats              coverage statistics
type Handler struct {
	service *Service
}

func NewHandler(service *Service) *Handler {
	return &Handler{service: service}
}

func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if !strings.HasPrefix(r.URL.Path, "/lyrics/") {
		http.NotFound(w, r)
		return
	}
	rest := strings.TrimPrefix(r.URL.Path, "/lyrics/")
	if rest == "" {
		http.NotFound(w, r)
		return
	}
	switch rest {
	case "stats":
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			methodNotAllowed(w)
			return
		}
		stats, err := h.service.Stats(r.Context())
		if err != nil {
			writeError(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, stats)
		return
	case "batch":
		if r.Method != http.MethodPost {
			methodNotAllowed(w)
			return
		}
		h.handleBatch(w, r)
		return
	}
	if strings.Contains(rest, "/") {
		http.NotFound(w, r)
		return
	}
	id := strings.TrimSpace(rest)
	if id == "" {
		http.NotFound(w, r)
		return
	}
	switch r.Method {
	case http.MethodGet, http.MethodHead:
		h.handleGet(w, r, id)
	case http.MethodPut:
		h.handlePut(w, r, id)
	case http.MethodDelete:
		h.handleDelete(w, r, id)
	default:
		methodNotAllowed(w)
	}
}

func (h *Handler) handleGet(w http.ResponseWriter, r *http.Request, id string) {
	refreshRaw := r.URL.Query().Get("refresh")
	refresh := refreshRaw == "1" || strings.EqualFold(refreshRaw, "true")
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	rec, err := h.service.Ensure(ctx, id, refresh)
	if err != nil {
		if errors.Is(err, ErrTrackNotFound) {
			writeError(w, http.StatusNotFound, "track not found")
			return
		}
		if errors.Is(err, context.DeadlineExceeded) {
			writeError(w, http.StatusGatewayTimeout, "歌词查询超时")
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	etag := rec.ETag
	if etag == "" {
		etag = rec.ComputeETag()
	}
	w.Header().Set("ETag", etag)
	w.Header().Set("Cache-Control", "private, max-age=0, must-revalidate")
	if !refresh && etag != "" && r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	body, err := json.Marshal(rec)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "encode failed")
		return
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodHead {
		return
	}
	_, _ = w.Write(body)
}

func (h *Handler) handlePut(w http.ResponseWriter, r *http.Request, id string) {
	body, err := io.ReadAll(io.LimitReader(r.Body, maxManualBody+1))
	if err != nil {
		writeError(w, http.StatusBadRequest, "读取请求体失败")
		return
	}
	if len(body) > maxManualBody {
		writeError(w, http.StatusRequestEntityTooLarge, "歌词内容过大")
		return
	}
	raw := strings.TrimSpace(string(body))
	if strings.HasPrefix(strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type"))), "application/json") {
		var payload struct {
			Lyrics string `json:"lyrics"`
			Text   string `json:"text"`
			Synced string `json:"synced"`
			Plain  string `json:"plain"`
		}
		if json.Unmarshal(body, &payload) == nil {
			switch {
			case strings.TrimSpace(payload.Lyrics) != "":
				raw = payload.Lyrics
			case strings.TrimSpace(payload.Text) != "":
				raw = payload.Text
			case strings.TrimSpace(payload.Synced) != "":
				raw = payload.Synced
			case strings.TrimSpace(payload.Plain) != "":
				raw = payload.Plain
			}
		}
	}
	if raw == "" {
		writeError(w, http.StatusBadRequest, "歌词内容为空")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()
	rec, err := h.service.PutManual(ctx, id, raw)
	if err != nil {
		switch {
		case errors.Is(err, ErrTrackNotFound):
			writeError(w, http.StatusNotFound, "track not found")
		case errors.Is(err, ErrEmptyLyrics):
			writeError(w, http.StatusBadRequest, "歌词内容为空或格式无法解析")
		default:
			writeError(w, http.StatusInternalServerError, err.Error())
		}
		return
	}
	w.Header().Set("ETag", rec.ETag)
	writeJSON(w, http.StatusOK, rec)
}

func (h *Handler) handleDelete(w http.ResponseWriter, r *http.Request, id string) {
	err := h.service.DeleteOverride(r.Context(), id)
	if err != nil {
		if errors.Is(err, ErrTrackNotFound) {
			writeError(w, http.StatusNotFound, "track not found")
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"track_id": id,
		"status":   StatusPending,
	})
}

func (h *Handler) handleBatch(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(io.LimitReader(r.Body, maxBatchBody+1))
	if err != nil {
		writeError(w, http.StatusBadRequest, "读取请求体失败")
		return
	}
	if len(body) > maxBatchBody {
		writeError(w, http.StatusRequestEntityTooLarge, "批量请求过大")
		return
	}
	var req struct {
		IDs []string `json:"ids"`
	}
	if err := json.Unmarshal(body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "请求格式错误")
		return
	}
	if len(req.IDs) > maxBatchIDs {
		req.IDs = req.IDs[:maxBatchIDs]
	}
	seen := make(map[string]bool, len(req.IDs))
	items := make(map[string]any, len(req.IDs))
	for _, rawID := range req.IDs {
		id := strings.TrimSpace(rawID)
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		rec, exists, err := h.service.Lookup(r.Context(), id)
		if err != nil {
			writeError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if !exists {
			continue
		}
		if rec != nil {
			items[id] = rec
		} else {
			items[id] = map[string]any{
				"track_id": id,
				"status":   StatusPending,
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"items": items})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	body, err := json.Marshal(v)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "encode failed")
		return
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

func writeError(w http.ResponseWriter, status int, message string) {
	body, _ := json.Marshal(map[string]string{"error": message})
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

func methodNotAllowed(w http.ResponseWriter) {
	writeError(w, http.StatusMethodNotAllowed, "method not allowed")
}
