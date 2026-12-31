package server

import (
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"

	"music-server/internal/auth"
	"music-server/internal/config"
	"music-server/internal/recommend"
	"music-server/internal/signal"
	"music-server/internal/store"
	"music-server/internal/turn"
)

type Server struct {
	cfg            *config.Config
	tokens         *auth.TokenManager
	store          *store.Store
	hub            *signal.Hub
	agentByID      map[string]config.AgentConfig
	agentIDByToken map[string]string
	upgrader       websocket.Upgrader
	loginLimiter   *loginLimiter
	devSeen        atomic.Int64
}

func New(cfg *config.Config, st *store.Store, hub *signal.Hub) *Server {
	s := &Server{
		cfg:            cfg,
		tokens:         auth.NewTokenManager(cfg.JWTSecret),
		store:          st,
		hub:            hub,
		agentByID:      make(map[string]config.AgentConfig),
		agentIDByToken: make(map[string]string),
		loginLimiter:   newLoginLimiter(),
		upgrader: websocket.Upgrader{
			ReadBufferSize:  64 * 1024,
			WriteBufferSize: 64 * 1024,
			CheckOrigin:     sameOriginRequest,
		},
	}
	for _, a := range cfg.Agents {
		s.agentByID[a.ID] = a
		s.agentIDByToken[a.Token] = a.ID
	}
	return s
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "time": time.Now().Unix()})
	})
	mux.HandleFunc("POST /api/v1/auth/login", s.handleLogin)
	mux.HandleFunc("GET /api/v1/agents", s.userAuth(s.handleAgents))
	mux.HandleFunc("GET /api/v1/library/tracks", s.userAuth(s.handleTracks))
	mux.HandleFunc("GET /api/v1/library/facets", s.userAuth(s.handleFacets))
	mux.HandleFunc("GET /api/v1/library/artists", s.userAuth(s.handleArtists))
	mux.HandleFunc("POST /api/v1/library/tracks/tags", s.userAuth(s.handleUpdateTags))
	mux.HandleFunc("DELETE /api/v1/library/tags", s.userAuth(s.handleDeleteTag))
	mux.HandleFunc("GET /api/v1/library/favorites", s.userAuth(s.handleFavorites))
	mux.HandleFunc("POST /api/v1/library/favorites", s.userAuth(s.handleSetFavorite))
	mux.HandleFunc("POST /api/v1/recommend/daily", s.userAuth(s.handleDailyRecommend))
	mux.HandleFunc("POST /api/v1/connect/session", s.userAuth(s.handleConnectSession))

	// APP 热更新：公开发布清单与文件下载（版本化文件名不可变，支持 Range 断点续传）
	mux.HandleFunc("GET /api/v1/app/release/latest", s.handleLatestRelease)
	mux.HandleFunc("GET /api/v1/app/release/files/{name}", s.handleReleaseFile)

	mux.HandleFunc("GET /api/v1/agent/config", s.agentAuth(s.handleAgentConfig))
	mux.HandleFunc("POST /api/v1/agent/heartbeat", s.agentAuth(s.handleAgentHeartbeat))
	mux.HandleFunc("POST /api/v1/agent/library/sync", s.agentAuth(s.handleAgentSync))

	// 天工坊：App 内提交需求，本机 worker 领取任务并上传试包（仅 owner 可用）
	mux.HandleFunc("GET /api/v1/dev/tasks", s.devOwner(s.handleDevTasks))
	mux.HandleFunc("POST /api/v1/dev/tasks", s.devOwner(s.handleDevCreate))
	mux.HandleFunc("POST /api/v1/dev/tasks/{taskId}/reply", s.devOwner(s.handleDevReply))
	mux.HandleFunc("POST /api/v1/dev/tasks/{taskId}/cancel", s.devOwner(s.handleDevCancel))
	mux.HandleFunc("POST /api/v1/dev/tasks/{taskId}/approve", s.devOwner(s.handleDevApprove))
	mux.HandleFunc("POST /api/v1/dev/tasks/{taskId}/continue", s.devOwner(s.handleDevContinue))
	mux.HandleFunc("GET /api/v1/dev/builds/{buildId}/download", s.devOwner(s.handleDevDownload))
	mux.HandleFunc("POST /api/v1/dev/worker/claim", s.devWorker(s.handleDevClaim))
	mux.HandleFunc("POST /api/v1/dev/worker/{taskId}/event", s.devWorker(s.handleDevEvent))
	mux.HandleFunc("POST /api/v1/dev/worker/{taskId}/apk", s.devWorker(s.handleDevApk))

	mux.HandleFunc("GET /ws/signal", s.handleSignalWS)
	return withCORS(mux)
}

func withCORS(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// 仅对同源浏览器请求回显 CORS 头；原生客户端通常不带 Origin，不受影响。
		if origin := strings.TrimSpace(r.Header.Get("Origin")); origin != "" && sameOriginRequest(r) {
			h := w.Header()
			h.Set("Access-Control-Allow-Origin", origin)
			h.Set("Vary", "Origin")
			h.Set("Access-Control-Allow-Headers", "Authorization, Content-Type")
			h.Set("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
		}
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, map[string]any{"error": code, "message": msg})
}

func decodeJSON(w http.ResponseWriter, r *http.Request, dst any, maxBytes int64) error {
	if maxBytes <= 0 {
		maxBytes = 4 << 20
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
	dec := json.NewDecoder(r.Body)
	if err := dec.Decode(dst); err != nil {
		return err
	}
	return nil
}

func (s *Server) userAuth(next func(http.ResponseWriter, *http.Request, string)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token := auth.BearerToken(r.Header.Get("Authorization"))
		user, err := s.tokens.Verify(token)
		if err != nil {
			writeErr(w, http.StatusUnauthorized, "unauthorized", err.Error())
			return
		}
		next(w, r, user)
	}
}

func (s *Server) agentAuth(next func(http.ResponseWriter, *http.Request, string)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token := auth.BearerToken(r.Header.Get("Authorization"))
		agentID, ok := s.agentIDByToken[token]
		if !ok || token == "" {
			writeErr(w, http.StatusUnauthorized, "unauthorized", "invalid agent token")
			return
		}
		next(w, r, agentID)
	}
}

type loginReq struct {
	Username string `json:"username"`
	Password string `json:"password"`
}

func (s *Server) handleLogin(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	if allowed, retryAfter := s.loginLimiter.allow(ip); !allowed {
		secs := int(retryAfter.Seconds())
		if secs < 1 {
			secs = 1
		}
		w.Header().Set("Retry-After", strconv.Itoa(secs))
		writeErr(w, http.StatusTooManyRequests, "too_many_attempts", "登录尝试过于频繁，请稍后再试")
		return
	}
	var req loginReq
	if err := decodeJSON(w, r, &req, 64<<10); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", err.Error())
		return
	}
	ok := false
	for _, u := range s.cfg.Users {
		if auth.SecureEqual(u.Username, req.Username) && auth.SecureEqual(u.Password, req.Password) {
			ok = true
			break
		}
	}
	if !ok {
		s.loginLimiter.fail(ip)
		writeErr(w, http.StatusUnauthorized, "bad_credentials", "用户名或密码错误")
		return
	}
	s.loginLimiter.reset(ip)
	token, exp, err := s.tokens.Issue(req.Username, time.Duration(s.cfg.TokenTTLSec)*time.Second)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "token_error", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"token":      token,
		"expires_at": exp,
		"username":   req.Username,
	})
}

func (s *Server) defaultAgentID() string {
	return s.cfg.Agents[0].ID
}

func (s *Server) handleAgents(w http.ResponseWriter, r *http.Request, _ string) {
	writeJSON(w, http.StatusOK, map[string]any{"agents": s.hub.ListAgents()})
}

func (s *Server) resolveAgentID(raw string) (string, bool) {
	agentID := strings.TrimSpace(raw)
	if agentID == "" {
		agentID = s.defaultAgentID()
	}
	if _, ok := s.agentByID[agentID]; !ok {
		return "", false
	}
	return agentID, true
}

func queryList(q url.Values, key string) []string {
	var out []string
	for _, raw := range q[key] {
		v := strings.TrimSpace(raw)
		if v != "" {
			out = append(out, v)
		}
	}
	return out
}

func queryIDList(q url.Values, key string) []string {
	var out []string
	for _, raw := range q[key] {
		for _, part := range strings.Split(raw, ",") {
			v := strings.TrimSpace(part)
			if v != "" {
				out = append(out, v)
			}
		}
	}
	return out
}

func queryIntList(q url.Values, key string) []int {
	var out []int
	for _, raw := range q[key] {
		for _, part := range strings.Split(raw, ",") {
			v, err := strconv.Atoi(strings.TrimSpace(part))
			if err == nil {
				out = append(out, v)
			}
		}
	}
	return out
}

// parseTrackFilter maps query parameters to store.Filter. Multi-value params use
// repeated keys (e.g. category=华语&category=欧美); ids/decade accept comma lists too.
func (s *Server) parseTrackFilter(r *http.Request, user string, limit, offset int) store.Filter {
	q := r.URL.Query()
	if limit <= 0 {
		limit = 100
	}
	if limit > 500 {
		limit = 500
	}
	if offset < 0 {
		offset = 0
	}
	return store.Filter{
		Q:          strings.TrimSpace(q.Get("q")),
		IDs:        queryIDList(q, "ids"),
		Artists:    queryList(q, "artist"),
		Categories: queryList(q, "category"),
		Langs:      queryList(q, "lang"),
		Exts:       queryList(q, "ext"),
		Tags:       queryList(q, "tag"),
		Genres:     queryList(q, "genre"),
		Albums:     queryList(q, "album"),
		Decades:    queryIntList(q, "decade"),
		Sort:       strings.TrimSpace(q.Get("sort")),
		UserID:     user,
		Limit:      limit,
		Offset:     offset,
	}
}

func (s *Server) handleTracks(w http.ResponseWriter, r *http.Request, user string) {
	agentID, ok := s.resolveAgentID(r.URL.Query().Get("agent_id"))
	if !ok {
		writeErr(w, http.StatusNotFound, "agent_unknown", "unknown agent")
		return
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	offset, _ := strconv.Atoi(r.URL.Query().Get("offset"))
	filter := s.parseTrackFilter(r, user, limit, offset)
	tracks, total, err := s.store.List(agentID, filter)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "db_error", err.Error())
		return
	}
	status, _ := s.hub.AgentStatus(agentID)
	if status.PublicCandidates == nil {
		status.PublicCandidates = []signal.PeerCandidate{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"tracks": tracks,
		"total":  total,
		"limit":  filter.Limit,
		"offset": filter.Offset,
		"agent":  status,
	})
}

func (s *Server) handleFacets(w http.ResponseWriter, r *http.Request, user string) {
	agentID, ok := s.resolveAgentID(r.URL.Query().Get("agent_id"))
	if !ok {
		writeErr(w, http.StatusNotFound, "agent_unknown", "unknown agent")
		return
	}
	filter := s.parseTrackFilter(r, user, 1, 0)
	facets, err := s.store.Facets(agentID, filter)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "db_error", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, facets)
}

func (s *Server) handleArtists(w http.ResponseWriter, r *http.Request, _ string) {
	agentID, ok := s.resolveAgentID(r.URL.Query().Get("agent_id"))
	if !ok {
		writeErr(w, http.StatusNotFound, "agent_unknown", "unknown agent")
		return
	}
	q := r.URL.Query()
	limit, _ := strconv.Atoi(q.Get("limit"))
	artists, err := s.store.Artists(agentID, q.Get("q"), q.Get("letter"), limit)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "db_error", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"artists": artists})
}

type dailyRecommendReq struct {
	AgentID    string            `json:"agent_id"`
	Date       string            `json:"date"`
	Limit      int               `json:"limit"`
	ExcludeIDs []string          `json:"exclude_ids"`
	Profile    recommend.Profile `json:"profile"`
}

func (s *Server) handleDailyRecommend(w http.ResponseWriter, r *http.Request, user string) {
	var req dailyRecommendReq
	if err := decodeJSON(w, r, &req, 1<<20); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", err.Error())
		return
	}
	date := strings.TrimSpace(req.Date)
	if date == "" {
		date = time.Now().Format("2006-01-02")
	} else {
		parsed, err := time.Parse("2006-01-02", date)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "bad_request", "date must be YYYY-MM-DD")
			return
		}
		date = parsed.Format("2006-01-02")
	}
	limit := req.Limit
	if limit <= 0 {
		limit = 30
	}
	if limit > 100 {
		limit = 100
	}
	agentID, ok := s.resolveAgentID(req.AgentID)
	if !ok {
		writeErr(w, http.StatusNotFound, "agent_unknown", "unknown agent")
		return
	}
	profile := req.Profile.Sanitized(200)
	pool, err := s.store.RecommendPool(agentID, user)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "db_error", err.Error())
		return
	}
	seed := user + "|" + agentID + "|" + date
	tracks := recommend.Pick(pool, profile, req.ExcludeIDs, seed, limit)
	if tracks == nil {
		tracks = []store.Track{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"date":   date,
		"tracks": tracks,
		"total":  len(tracks),
	})
}

type updateTagsReq struct {
	AgentID  string   `json:"agent_id"`
	TrackIDs []string `json:"track_ids"`
	Add      []string `json:"add"`
	Remove   []string `json:"remove"`
}

func (s *Server) handleUpdateTags(w http.ResponseWriter, r *http.Request, user string) {
	var req updateTagsReq
	if err := decodeJSON(w, r, &req, 1<<20); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", err.Error())
		return
	}
	agentID, ok := s.resolveAgentID(req.AgentID)
	if !ok {
		writeErr(w, http.StatusNotFound, "agent_unknown", "unknown agent")
		return
	}
	if len(req.TrackIDs) == 0 {
		writeErr(w, http.StatusBadRequest, "bad_request", "track_ids is required")
		return
	}
	if len(req.TrackIDs) > 500 {
		writeErr(w, http.StatusBadRequest, "bad_request", "too many track_ids (max 500)")
		return
	}
	if err := s.store.UpdateUserTags(user, agentID, req.TrackIDs, req.Add, req.Remove); err != nil {
		writeErr(w, http.StatusInternalServerError, "db_error", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"tracks":  len(req.TrackIDs),
		"added":   len(req.Add),
		"removed": len(req.Remove),
	})
}

func (s *Server) handleFavorites(w http.ResponseWriter, r *http.Request, user string) {
	agentID, ok := s.resolveAgentID(r.URL.Query().Get("agent_id"))
	if !ok {
		writeErr(w, http.StatusNotFound, "agent_unknown", "unknown agent")
		return
	}
	tracks, err := s.store.ListFavorites(user, agentID)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "db_error", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"favorites": tracks,
		"total":     len(tracks),
		"agent_id":  agentID,
	})
}

type setFavoriteReq struct {
	AgentID  string       `json:"agent_id"`
	TrackID  string       `json:"track_id"`
	Favorite *bool        `json:"favorite"`
	Track    *store.Track `json:"track"`
}

func (s *Server) handleSetFavorite(w http.ResponseWriter, r *http.Request, user string) {
	var req setFavoriteReq
	if err := decodeJSON(w, r, &req, 64<<10); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", err.Error())
		return
	}
	trackID := strings.TrimSpace(req.TrackID)
	if trackID == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "track_id is required")
		return
	}
	if len(trackID) > 256 {
		writeErr(w, http.StatusBadRequest, "bad_request", "track_id is too long")
		return
	}
	if req.Favorite == nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "favorite is required")
		return
	}
	agentID, ok := s.resolveAgentID(req.AgentID)
	if !ok {
		writeErr(w, http.StatusNotFound, "agent_unknown", "unknown agent")
		return
	}
	var err error
	if *req.Favorite {
		trackJSON := ""
		if req.Track != nil {
			track := *req.Track
			track.ID = strings.TrimSpace(track.ID)
			if track.ID != "" && track.ID != trackID {
				writeErr(w, http.StatusBadRequest, "bad_request", "track.id must match track_id")
				return
			}
			track.ID = trackID
			raw, merr := json.Marshal(track)
			if merr != nil {
				writeErr(w, http.StatusInternalServerError, "encode_error", merr.Error())
				return
			}
			trackJSON = string(raw)
		}
		err = s.store.AddFavorite(user, agentID, trackID, trackJSON)
	} else {
		err = s.store.RemoveFavorite(user, agentID, trackID)
	}
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "db_error", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"track_id": trackID,
		"favorite": *req.Favorite,
	})
}

func (s *Server) handleDeleteTag(w http.ResponseWriter, r *http.Request, user string) {
	tag := strings.TrimSpace(r.URL.Query().Get("tag"))
	if tag == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "tag is required")
		return
	}
	agentID := strings.TrimSpace(r.URL.Query().Get("agent_id"))
	if agentID != "" {
		if _, ok := s.resolveAgentID(agentID); !ok {
			writeErr(w, http.StatusNotFound, "agent_unknown", "unknown agent")
			return
		}
	}
	if err := s.store.DeleteUserTag(user, agentID, tag); err != nil {
		writeErr(w, http.StatusInternalServerError, "db_error", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

type connectReq struct {
	AgentID string `json:"agent_id"`
}

func (s *Server) handleConnectSession(w http.ResponseWriter, r *http.Request, user string) {
	var req connectReq
	if r.Body != nil {
		if err := decodeJSON(w, r, &req, 64<<10); err != nil && !errors.Is(err, http.ErrBodyNotAllowed) {
			// Empty body is acceptable; only reject malformed JSON payloads with content.
			if !strings.Contains(err.Error(), "EOF") {
				writeErr(w, http.StatusBadRequest, "bad_request", err.Error())
				return
			}
		}
	}
	agentID := req.AgentID
	if agentID == "" {
		agentID = s.defaultAgentID()
	}
	sess, err := s.hub.CreateSession(user, agentID, time.Duration(s.cfg.SessionTTLSec)*time.Second)
	if err != nil {
		switch {
		case errors.Is(err, signal.ErrAgentUnknown):
			writeErr(w, http.StatusNotFound, "agent_unknown", "未知的本地代理")
		case errors.Is(err, signal.ErrAgentOffline):
			writeErr(w, http.StatusConflict, "agent_offline", "本地代理不在线，请确认 music-agent 已启动并连接腾讯服务器")
		default:
			writeErr(w, http.StatusInternalServerError, "session_error", err.Error())
		}
		return
	}
	status, _ := s.hub.AgentStatus(agentID)
	if status.PublicCandidates == nil {
		status.PublicCandidates = []signal.PeerCandidate{}
	}
	ice := turn.IceServers(s.cfg.TURN, user)
	if ice == nil {
		ice = []turn.ICEServer{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"session_id":      sess.ID,
		"session_token":   sess.Token,
		"agent_id":        sess.AgentID,
		"agent_online":    status.Online,
		"peer_candidates": status.PublicCandidates,
		"ice_servers":     ice,
		"expires_at":      sess.ExpiresAt.Unix(),
		"signal_path":     "/ws/signal?role=app&session_id=" + sess.ID + "&token=" + sess.Token,
	})
}

func (s *Server) handleAgentConfig(w http.ResponseWriter, r *http.Request, agentID string) {
	ice := turn.IceServers(s.cfg.TURN, "agent-"+agentID)
	if ice == nil {
		ice = []turn.ICEServer{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"agent_id":           agentID,
		"ice_servers":        ice,
		"heartbeat_sec":      30,
		"probe_interval_sec": 300,
		"session_ttl_sec":    s.cfg.SessionTTLSec,
	})
}

type heartbeatReq struct {
	LibraryVersion   int64                  `json:"library_version"`
	PublicCandidates []signal.PeerCandidate `json:"public_candidates"`
	NatType          string                 `json:"nat_type"`
}

func (s *Server) handleAgentHeartbeat(w http.ResponseWriter, r *http.Request, agentID string) {
	var req heartbeatReq
	if err := decodeJSON(w, r, &req, 1<<20); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", err.Error())
		return
	}
	s.hub.UpdateAgent(agentID, req.LibraryVersion, req.PublicCandidates, req.NatType)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "server_time": time.Now().Unix()})
}

type syncReq struct {
	Version int64         `json:"version"`
	Reset   bool          `json:"reset"`
	Tracks  []store.Track `json:"tracks"`
	Removed []string      `json:"removed"`
}

func (s *Server) handleAgentSync(w http.ResponseWriter, r *http.Request, agentID string) {
	var req syncReq
	if err := decodeJSON(w, r, &req, 128<<20); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", err.Error())
		return
	}
	if err := s.store.Sync(agentID, req.Version, req.Reset, req.Tracks, req.Removed); err != nil {
		writeErr(w, http.StatusInternalServerError, "db_error", err.Error())
		return
	}
	s.hub.SetAgentVersion(agentID, req.Version)
	log.Printf("catalog: agent=%s sync version=%d reset=%v tracks=%d removed=%d",
		agentID, req.Version, req.Reset, len(req.Tracks), len(req.Removed))
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":            true,
		"version":       req.Version,
		"tracks_synced": len(req.Tracks),
	})
}

func (s *Server) handleSignalWS(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	role := q.Get("role")
	switch role {
	case "agent":
		agentID := q.Get("agent_id")
		token := q.Get("token")
		if token == "" {
			token = auth.BearerToken(r.Header.Get("Authorization"))
		}
		expected, ok := s.agentByID[agentID]
		if !ok || !auth.SecureEqual(expected.Token, token) {
			writeErr(w, http.StatusUnauthorized, "unauthorized", "invalid agent credentials")
			return
		}
		conn, err := s.upgrader.Upgrade(w, r, nil)
		if err != nil {
			log.Printf("signal: upgrade agent failed: %v", err)
			return
		}
		s.hub.HandleAgentWS(conn, agentID)
	case "app":
		conn, err := s.upgrader.Upgrade(w, r, nil)
		if err != nil {
			log.Printf("signal: upgrade app failed: %v", err)
			return
		}
		s.hub.HandleAppWS(conn, q.Get("session_id"), q.Get("token"))
	default:
		writeErr(w, http.StatusBadRequest, "bad_request", "unknown role")
	}
}
