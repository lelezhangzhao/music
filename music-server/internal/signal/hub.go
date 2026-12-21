package signal

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

var (
	ErrAgentUnknown = errors.New("agent unknown")
	ErrAgentOffline = errors.New("agent offline")
	ErrSessionGone  = errors.New("session not found or expired")
	ErrSessionAuth  = errors.New("invalid session token")
)

type PeerCandidate struct {
	Address  string `json:"address"`
	Family   string `json:"family"`
	Protocol string `json:"protocol"`
	Source   string `json:"source"`
}

type AgentStatus struct {
	AgentID          string          `json:"agent_id"`
	Online           bool            `json:"online"`
	LastSeen         int64           `json:"last_seen"`
	LibraryVersion   int64           `json:"library_version"`
	PublicCandidates []PeerCandidate `json:"public_candidates"`
	NatType          string          `json:"nat_type,omitempty"`
}

type Session struct {
	ID        string
	Token     string
	AgentID   string
	User      string
	CreatedAt time.Time
	ExpiresAt time.Time

	ttl time.Duration
	app *wsConn
}

type agentState struct {
	status AgentStatus
	conn   *wsConn
}

type Hub struct {
	mu       sync.Mutex
	agents   map[string]*agentState
	sessions map[string]*Session
}

func NewHub(agentIDs []string) *Hub {
	h := &Hub{
		agents:   make(map[string]*agentState),
		sessions: make(map[string]*Session),
	}
	for _, id := range agentIDs {
		h.agents[id] = &agentState{status: AgentStatus{AgentID: id}}
	}
	return h
}

func randomID(n int) string {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		panic("crypto/rand: " + err.Error())
	}
	return hex.EncodeToString(buf)
}

func (h *Hub) UpdateAgent(agentID string, version int64, candidates []PeerCandidate, natType string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	st, ok := h.agents[agentID]
	if !ok {
		return
	}
	st.status.LastSeen = time.Now().Unix()
	if version > 0 {
		st.status.LibraryVersion = version
	}
	if candidates != nil {
		st.status.PublicCandidates = candidates
	}
	if natType != "" {
		if len(natType) > 32 {
			natType = natType[:32]
		}
		st.status.NatType = natType
	}
}

func (h *Hub) SetAgentVersion(agentID string, version int64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if st, ok := h.agents[agentID]; ok {
		st.status.LastSeen = time.Now().Unix()
		st.status.LibraryVersion = version
	}
}

func (h *Hub) AgentStatus(agentID string) (AgentStatus, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	st, ok := h.agents[agentID]
	if !ok {
		return AgentStatus{}, false
	}
	out := st.status
	out.Online = st.conn != nil
	if st.status.PublicCandidates != nil {
		out.PublicCandidates = append([]PeerCandidate(nil), st.status.PublicCandidates...)
	}
	return out, true
}

func (h *Hub) ListAgents() []AgentStatus {
	h.mu.Lock()
	defer h.mu.Unlock()
	out := make([]AgentStatus, 0, len(h.agents))
	for _, st := range h.agents {
		s := st.status
		s.Online = st.conn != nil
		out = append(out, s)
	}
	return out
}

func (h *Hub) CreateSession(user, agentID string, ttl time.Duration) (*Session, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	st, ok := h.agents[agentID]
	if !ok {
		return nil, ErrAgentUnknown
	}
	if st.conn == nil {
		return nil, ErrAgentOffline
	}
	now := time.Now()
	s := &Session{
		ID:        randomID(16),
		Token:     randomID(24),
		AgentID:   agentID,
		User:      user,
		CreatedAt: now,
		ExpiresAt: now.Add(ttl),
		ttl:       ttl,
	}
	h.sessions[s.ID] = s
	cp := *s
	// Ask the agent to prepare a fresh peer connection slot.
	st.conn.enqueue(map[string]any{
		"type":       "session_ready",
		"session_id": cp.ID,
	})
	return &cp, nil
}

func (h *Hub) StartCleanup(stop <-chan struct{}) {
	t := time.NewTicker(30 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-stop:
			return
		case <-t.C:
			h.cleanupExpired(time.Now())
		}
	}
}

// cleanupExpired drops idle expired sessions. Sessions with an attached app
// websocket are kept: long-lived relayed playback keeps using the same
// DataChannel even though the signaling session TTL has elapsed.
func (h *Hub) cleanupExpired(now time.Time) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for id, s := range h.sessions {
		if now.After(s.ExpiresAt) && s.app == nil {
			delete(h.sessions, id)
		}
	}
}

// touchSession extends the signaling TTL when the app connection is active.
func (h *Hub) touchSession(s *Session) {
	if s == nil {
		return
	}
	h.mu.Lock()
	if s.ttl > 0 {
		s.ExpiresAt = time.Now().Add(s.ttl)
	}
	h.mu.Unlock()
}

// ---- websocket plumbing ----

type wsConn struct {
	ws        *websocket.Conn
	send      chan []byte
	done      chan struct{}
	closeOnce sync.Once
}

func newWSConn(ws *websocket.Conn) *wsConn {
	c := &wsConn{
		ws:   ws,
		send: make(chan []byte, 64),
		done: make(chan struct{}),
	}
	go c.writePump()
	return c
}

func (c *wsConn) writePump() {
	ticker := time.NewTicker(20 * time.Second)
	defer func() {
		ticker.Stop()
		c.close()
	}()
	for {
		select {
		case <-c.done:
			return
		case msg := <-c.send:
			_ = c.ws.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if err := c.ws.WriteMessage(websocket.TextMessage, msg); err != nil {
				return
			}
		case <-ticker.C:
			_ = c.ws.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if err := c.ws.WriteMessage(websocket.PingMessage, nil); err != nil {
				return
			}
		}
	}
}

func (c *wsConn) enqueue(v any) bool {
	raw, err := json.Marshal(v)
	if err != nil {
		return false
	}
	select {
	case <-c.done:
		return false
	case c.send <- raw:
		return true
	default:
		// Slow consumer: drop the connection rather than block signaling.
		log.Printf("signal: websocket send queue full, closing connection")
		c.close()
		return false
	}
}

func (c *wsConn) close() {
	c.closeOnce.Do(func() {
		close(c.done)
		_ = c.ws.Close()
	})
}

type incomingMsg struct {
	Type      string          `json:"type"`
	SessionID string          `json:"session_id,omitempty"`
	SDP       json.RawMessage `json:"sdp,omitempty"`
	Candidate json.RawMessage `json:"candidate,omitempty"`
	Reason    string          `json:"reason,omitempty"`
}

func readLoop(ws *websocket.Conn, handle func([]byte) bool) {
	_ = ws.SetReadDeadline(time.Now().Add(75 * time.Second))
	ws.SetPongHandler(func(string) error {
		return ws.SetReadDeadline(time.Now().Add(75 * time.Second))
	})
	for {
		mt, data, err := ws.ReadMessage()
		if err != nil {
			return
		}
		if mt != websocket.TextMessage && mt != websocket.BinaryMessage {
			continue
		}
		_ = ws.SetReadDeadline(time.Now().Add(75 * time.Second))
		if !handle(data) {
			return
		}
	}
}

// HandleAgentWS runs the signaling loop for the local agent connection.
func (h *Hub) HandleAgentWS(ws *websocket.Conn, agentID string) {
	c := newWSConn(ws)
	h.mu.Lock()
	st, ok := h.agents[agentID]
	if !ok {
		h.mu.Unlock()
		c.close()
		return
	}
	old := st.conn
	st.conn = c
	st.status.LastSeen = time.Now().Unix()
	h.mu.Unlock()
	if old != nil {
		old.enqueue(map[string]any{"type": "replaced"})
		old.close()
	}
	log.Printf("signal: agent %s online", agentID)
	c.enqueue(map[string]any{
		"type":        "registered",
		"agent_id":    agentID,
		"server_time": time.Now().Unix(),
	})

	defer func() {
		c.close()
		h.mu.Lock()
		active := st.conn == c
		var affected []*wsConn
		if active {
			st.conn = nil
			for id, s := range h.sessions {
				if s.AgentID == agentID {
					if s.app != nil {
						affected = append(affected, s.app)
					}
					delete(h.sessions, id)
				}
			}
		}
		h.mu.Unlock()
		for _, app := range affected {
			app.enqueue(map[string]any{"type": "peer_offline"})
		}
		if active {
			log.Printf("signal: agent %s offline", agentID)
		}
	}()

	readLoop(ws, func(data []byte) bool {
		var msg incomingMsg
		if err := json.Unmarshal(data, &msg); err != nil {
			return true
		}
		switch msg.Type {
		case "hello":
			// Metadata-only message; REST heartbeat carries candidates.
			return true
		case "answer", "candidate":
			h.mu.Lock()
			s := h.sessions[msg.SessionID]
			var app *wsConn
			if s != nil && s.AgentID == agentID && time.Now().Before(s.ExpiresAt) {
				app = s.app
			}
			h.mu.Unlock()
			if app == nil {
				return true
			}
			out := map[string]any{
				"type":       msg.Type,
				"session_id": msg.SessionID,
			}
			if len(msg.SDP) > 0 {
				out["sdp"] = msg.SDP
			}
			if len(msg.Candidate) > 0 {
				out["candidate"] = msg.Candidate
			}
			app.enqueue(out)
		case "bye":
			h.mu.Lock()
			s := h.sessions[msg.SessionID]
			var app *wsConn
			if s != nil && s.AgentID == agentID {
				app = s.app
				delete(h.sessions, msg.SessionID)
			}
			h.mu.Unlock()
			if app != nil {
				app.enqueue(map[string]any{"type": "bye", "session_id": msg.SessionID})
			}
		}
		return true
	})
}

// HandleAppWS runs the signaling loop for an app session.
func (h *Hub) HandleAppWS(ws *websocket.Conn, sessionID, token string) {
	h.mu.Lock()
	s, ok := h.sessions[sessionID]
	if !ok || time.Now().After(s.ExpiresAt) || s.Token != token {
		h.mu.Unlock()
		_ = ws.WriteJSON(map[string]any{"type": "error", "message": "invalid or expired session"})
		_ = ws.Close()
		return
	}
	st := h.agents[s.AgentID]
	if st == nil || st.conn == nil {
		h.mu.Unlock()
		_ = ws.WriteJSON(map[string]any{"type": "error", "message": "agent offline"})
		_ = ws.Close()
		return
	}
	agentID := s.AgentID
	agentConn := st.conn
	c := newWSConn(ws)
	if s.app != nil {
		s.app.close()
	}
	s.app = c
	expiresAt := s.ExpiresAt.Unix()
	h.mu.Unlock()

	c.enqueue(map[string]any{
		"type":       "session_ok",
		"session_id": sessionID,
		"agent_id":   agentID,
		"expires_at": expiresAt,
	})
	log.Printf("signal: app attached session=%s agent=%s user=%s", sessionID, agentID, s.User)

	defer func() {
		c.close()
		h.mu.Lock()
		if s.app == c {
			s.app = nil
		}
		h.mu.Unlock()
		agentConn.enqueue(map[string]any{"type": "bye", "session_id": sessionID, "reason": "app_disconnected"})
	}()

	readLoop(ws, func(data []byte) bool {
		// Any message from the app keeps an active signaling session alive.
		h.touchSession(s)
		var msg incomingMsg
		if err := json.Unmarshal(data, &msg); err != nil {
			return true
		}
		switch msg.Type {
		case "offer", "candidate", "bye":
			if msg.Type == "bye" {
				agentConn.enqueue(map[string]any{"type": "bye", "session_id": sessionID, "reason": msg.Reason})
				h.mu.Lock()
				delete(h.sessions, sessionID)
				h.mu.Unlock()
				return false
			}
			out := map[string]any{
				"type":       msg.Type,
				"session_id": sessionID,
			}
			if len(msg.SDP) > 0 {
				out["sdp"] = msg.SDP
			}
			if len(msg.Candidate) > 0 {
				out["candidate"] = msg.Candidate
			}
			if !agentConn.enqueue(out) {
				c.enqueue(map[string]any{"type": "peer_offline"})
				return false
			}
		}
		return true
	})
}
