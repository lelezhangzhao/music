package peer

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"

	"music-agent/internal/control"
	"music-agent/internal/model"
	"music-agent/internal/tunnel"
)

var (
	errSessionClosed = errors.New("session closed")
	errNoDataChannel = errors.New("data channel not ready")
)

const (
	// pendingCandidateTTL 未被消费的 ICE candidate 最长保留时间。
	pendingCandidateTTL = 30 * time.Second
	// pendingCandidateMaxPerSession 单会话 pending candidate 上限。
	pendingCandidateMaxPerSession = 64
	// pendingSessionMax 全局 pending 会话队列上限。
	pendingSessionMax = 64
)

type pendingCandidate struct {
	init webrtc.ICECandidateInit
	at   time.Time
}

type Manager struct {
	client    *control.Client
	streams   http.Handler
	versionFn func() int64

	mu            sync.Mutex
	iceConfig     []model.ICEServer
	candidates    []model.PeerCandidate
	natType       string
	sessions      map[string]*peerSession
	pending       map[string][]pendingCandidate
	pendingWarnAt time.Time

	// now 仅测试注入用；为 nil 时使用 time.Now。
	now func() time.Time

	wsMu sync.Mutex
	ws   *websocket.Conn
}

func NewManager(client *control.Client, streams http.Handler, versionFn func() int64) *Manager {
	return &Manager{
		client:    client,
		streams:   streams,
		versionFn: versionFn,
		sessions:  map[string]*peerSession{},
		pending:   map[string][]pendingCandidate{},
	}
}

func (m *Manager) Run(ctx context.Context) {
	backoff := time.Second
	for {
		if ctx.Err() != nil {
			return
		}
		connected, err := m.runOnce(ctx)
		if ctx.Err() != nil {
			return
		}
		if connected {
			backoff = time.Second
		}
		log.Printf("peer: signaling disconnected (%v), reconnecting in %s", err, backoff)
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		backoff *= 2
		if backoff > 15*time.Second {
			backoff = 15 * time.Second
		}
	}
}

func (m *Manager) runOnce(ctx context.Context) (bool, error) {
	cfgResp, cfgErr := m.client.FetchConfig(ctx)
	if cfgErr != nil {
		log.Printf("peer: fetch agent config failed: %v", cfgErr)
	} else {
		m.setICEConfig(cfgResp.ICEServers)
	}
	hbInterval := 30 * time.Second
	probeInterval := 5 * time.Minute
	if cfgResp != nil {
		if cfgResp.HeartbeatSec > 0 {
			hbInterval = time.Duration(cfgResp.HeartbeatSec) * time.Second
		}
		if cfgResp.ProbeIntervalSec > 0 {
			probeInterval = time.Duration(cfgResp.ProbeIntervalSec) * time.Second
		}
	}

	signalURL, err := m.client.SignalURL()
	if err != nil {
		return false, err
	}
	dialer := websocket.Dialer{HandshakeTimeout: 10 * time.Second}
	ws, resp, err := dialer.DialContext(ctx, signalURL, nil)
	if err != nil {
		if resp != nil {
			return false, fmt.Errorf("dial %s: HTTP %s", signalURL, resp.Status)
		}
		return false, err
	}
	defer ws.Close()

	m.wsMu.Lock()
	m.ws = ws
	m.wsMu.Unlock()

	log.Printf("peer: connected to signaling server %s", m.clientURLForLog())
	if err := m.sendSignal(ws, map[string]any{
		"type":            "hello",
		"agent_id":        m.client.AgentID(),
		"library_version": m.versionFn(),
	}); err != nil {
		m.clearWS(ws)
		return true, err
	}

	wsDone := make(chan struct{})
	defer func() {
		close(wsDone)
		m.clearWS(ws)
		m.closeAllSessions()
	}()

	go m.heartbeatLoop(ctx, wsDone, hbInterval)
	go m.probeLoop(ctx, wsDone, probeInterval)

	for {
		_, data, err := ws.ReadMessage()
		if err != nil {
			return true, err
		}
		m.handleSignal(ws, data)
	}
}

func (m *Manager) clientURLForLog() string {
	u, _ := m.client.SignalURL()
	return strings.Split(u, "?")[0]
}

func (m *Manager) setICEConfig(ice []model.ICEServer) {
	m.mu.Lock()
	m.iceConfig = append([]model.ICEServer(nil), ice...)
	m.mu.Unlock()
}

func (m *Manager) getICEConfig() []model.ICEServer {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]model.ICEServer(nil), m.iceConfig...)
}

func (m *Manager) setCandidates(c []model.PeerCandidate) {
	m.mu.Lock()
	m.candidates = append([]model.PeerCandidate(nil), c...)
	m.mu.Unlock()
}

func (m *Manager) getCandidates() []model.PeerCandidate {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.candidates == nil {
		return []model.PeerCandidate{}
	}
	return append([]model.PeerCandidate(nil), m.candidates...)
}

func (m *Manager) setNatType(natType string) {
	m.mu.Lock()
	m.natType = natType
	m.mu.Unlock()
}

func (m *Manager) getNatType() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.natType
}

func (m *Manager) heartbeatLoop(ctx context.Context, done <-chan struct{}, interval time.Duration) {
	send := func() {
		hctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
		if err := m.client.Heartbeat(hctx, m.versionFn(), m.getCandidates(), m.getNatType()); err != nil {
			log.Printf("peer: heartbeat failed: %v", err)
		}
	}
	send()
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-done:
			return
		case <-t.C:
			send()
		}
	}
}

func (m *Manager) probeLoop(ctx context.Context, done <-chan struct{}, interval time.Duration) {
	run := func() {
		// Refresh config to obtain fresh ICE servers before probing.
		if cfgResp, err := m.client.FetchConfig(ctx); err == nil {
			m.setICEConfig(cfgResp.ICEServers)
		}
		ice := m.getICEConfig()
		// STUN-only: never consume TURN relay ports just to discover candidates.
		direct := directICEServers(ice)
		pctx, cancel := context.WithTimeout(ctx, 8*time.Second)
		cands := Probe(pctx, direct)
		cancel()
		m.setCandidates(cands)
		log.Printf("peer: discovered %d public candidates (stun-only)", len(cands))

		nctx, ncancel := context.WithTimeout(ctx, 6*time.Second)
		nat := ProbeNATForICE(nctx, ice, 4*time.Second)
		ncancel()
		if nat != "" {
			m.setNatType(nat)
			log.Printf("peer: nat_type=%s", nat)
		}

		hctx, hcancel := context.WithTimeout(ctx, 10*time.Second)
		defer hcancel()
		if err := m.client.Heartbeat(hctx, m.versionFn(), cands, m.getNatType()); err != nil {
			log.Printf("peer: heartbeat after probe failed: %v", err)
		}
	}
	go run()
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-done:
			return
		case <-t.C:
			go run()
		}
	}
}

func (m *Manager) sendSignal(ws *websocket.Conn, v any) error {
	m.wsMu.Lock()
	defer m.wsMu.Unlock()
	if m.ws != ws {
		return errors.New("signaling connection changed")
	}
	_ = ws.SetWriteDeadline(time.Now().Add(10 * time.Second))
	return ws.WriteJSON(v)
}

func (m *Manager) clearWS(ws *websocket.Conn) {
	m.wsMu.Lock()
	if m.ws == ws {
		m.ws = nil
	}
	m.wsMu.Unlock()
}

type sdpPayload struct {
	Type string `json:"type"`
	SDP  string `json:"sdp"`
}

type signalMsg struct {
	Type      string                   `json:"type"`
	SessionID string                   `json:"session_id"`
	SDP       *sdpPayload              `json:"sdp"`
	Candidate *webrtc.ICECandidateInit `json:"candidate"`
	Reason    string                   `json:"reason"`
	ICEMode   string                   `json:"ice_mode"`
}

func (m *Manager) handleSignal(ws *websocket.Conn, raw []byte) {
	var msg signalMsg
	if err := jsonUnmarshal(raw, &msg); err != nil {
		log.Printf("peer: bad signal message: %v", err)
		return
	}
	switch msg.Type {
	case "offer":
		if msg.SessionID == "" || msg.SDP == nil || msg.SDP.SDP == "" {
			return
		}
		go m.handleOffer(ws, msg.SessionID, msg.SDP.SDP, msg.ICEMode)
	case "candidate":
		if msg.SessionID == "" || msg.Candidate == nil {
			return
		}
		m.addRemoteCandidate(msg.SessionID, *msg.Candidate)
	case "bye", "peer_offline":
		m.closeSession(msg.SessionID)
	case "registered", "session_ready", "replaced":
		log.Printf("peer: signal %s session=%s", msg.Type, msg.SessionID)
	default:
		log.Printf("peer: ignored signal type=%s", msg.Type)
	}
}

func (m *Manager) handleOffer(ws *websocket.Conn, sessionID, offerSDP, iceMode string) {
	ice := m.getICEConfig()
	log.Printf("peer: session=%s offer received ice_mode=%q candidates=%s", sessionID, iceMode, candidateTypeSummary(offerSDP))

	m.mu.Lock()
	old := m.sessions[sessionID]
	delete(m.sessions, sessionID)
	m.mu.Unlock()
	if old != nil {
		old.close()
	}

	pc, err := newPeerConnection(ice)
	if err != nil {
		log.Printf("peer: create PC failed: %v", err)
		_ = m.sendSignal(ws, map[string]any{"type": "bye", "session_id": sessionID, "reason": "pc_create_failed"})
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	ps := &peerSession{
		id:          sessionID,
		manager:     m,
		pc:          pc,
		ctx:         ctx,
		cancel:      cancel,
		startedAt:   time.Now(),
		lowSignal:   make(chan struct{}, 1),
		closed:      make(chan struct{}),
		streams:     map[uint32]context.CancelFunc{},
		pendingReqs: map[uint32]*pendingRequest{},
	}

	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil {
			return
		}
		init := c.ToJSON()
		if err := m.sendSignal(ws, map[string]any{
			"type":       "candidate",
			"session_id": sessionID,
			"candidate":  init,
		}); err != nil {
			log.Printf("peer: send candidate failed session=%s: %v", sessionID, err)
		}
	})
	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		log.Printf("peer: session=%s connection state=%s", sessionID, state.String())
		switch state {
		case webrtc.PeerConnectionStateConnected:
			ps.logConnected()
		case webrtc.PeerConnectionStateFailed:
			go m.closeSession(sessionID)
		}
	})
	pc.OnDataChannel(func(dc *webrtc.DataChannel) {
		ps.attachDataChannel(dc)
	})

	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: offerSDP}); err != nil {
		log.Printf("peer: set remote description failed: %v", err)
		cancel()
		_ = pc.Close()
		_ = m.sendSignal(ws, map[string]any{"type": "bye", "session_id": sessionID, "reason": "bad_offer"})
		return
	}

	m.mu.Lock()
	m.sessions[sessionID] = ps
	pending := m.takePendingLocked(sessionID, m.nowTime())
	m.mu.Unlock()
	for _, cand := range pending {
		if err := pc.AddICECandidate(cand); err != nil {
			log.Printf("peer: add pending candidate failed: %v", err)
		}
	}

	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		log.Printf("peer: create answer failed: %v", err)
		m.closeSession(sessionID)
		return
	}
	if err := pc.SetLocalDescription(answer); err != nil {
		log.Printf("peer: set local description failed: %v", err)
		m.closeSession(sessionID)
		return
	}
	if err := m.sendSignal(ws, map[string]any{
		"type":       "answer",
		"session_id": sessionID,
		"sdp":        sdpPayload{Type: "answer", SDP: answer.SDP},
	}); err != nil {
		log.Printf("peer: send answer failed: %v", err)
		m.closeSession(sessionID)
		return
	}
	log.Printf("peer: session=%s answer sent", sessionID)
}

func (m *Manager) addRemoteCandidate(sessionID string, cand webrtc.ICECandidateInit) {
	m.mu.Lock()
	ps := m.sessions[sessionID]
	if ps == nil {
		m.addPendingLocked(sessionID, cand, m.nowTime())
		m.mu.Unlock()
		return
	}
	m.mu.Unlock()
	if err := ps.pc.AddICECandidate(cand); err != nil {
		log.Printf("peer: add candidate failed session=%s: %v (buffering)", sessionID, err)
		m.mu.Lock()
		m.addPendingLocked(sessionID, cand, m.nowTime())
		m.mu.Unlock()
	}
}

func (m *Manager) nowTime() time.Time {
	if m.now != nil {
		return m.now()
	}
	return time.Now()
}

func (m *Manager) takePendingLocked(sessionID string, now time.Time) []webrtc.ICECandidateInit {
	list := m.pending[sessionID]
	delete(m.pending, sessionID)
	if len(list) == 0 {
		return nil
	}
	out := make([]webrtc.ICECandidateInit, 0, len(list))
	for _, pc := range list {
		if now.Sub(pc.at) <= pendingCandidateTTL {
			out = append(out, pc.init)
		}
	}
	return out
}

// addPendingLocked 将 candidate 放入会话的待消费队列，带 TTL 与容量上限保护。
// 调用方需持有 m.mu。
func (m *Manager) addPendingLocked(sessionID string, cand webrtc.ICECandidateInit, now time.Time) {
	if m.pending == nil {
		m.pending = map[string][]pendingCandidate{}
	}
	list, exists := m.pending[sessionID]
	if !exists && len(m.pending) >= pendingSessionMax {
		m.prunePendingLocked(now)
	}
	if !exists && len(m.pending) >= pendingSessionMax {
		// 仍然超限：淘汰任意一个会话队列，避免异常 candidate 无限占用内存。
		for sid := range m.pending {
			delete(m.pending, sid)
			break
		}
		if now.Sub(m.pendingWarnAt) >= 5*time.Second {
			log.Printf("peer: pending candidate session cap reached (%d), dropping extra queue", pendingSessionMax)
			m.pendingWarnAt = now
		}
	}
	kept := list[:0]
	for _, pc := range list {
		if now.Sub(pc.at) <= pendingCandidateTTL {
			kept = append(kept, pc)
		}
	}
	if len(kept) >= pendingCandidateMaxPerSession {
		m.pending[sessionID] = kept
		return
	}
	kept = append(kept, pendingCandidate{init: cand, at: now})
	m.pending[sessionID] = kept
}

func (m *Manager) prunePendingLocked(now time.Time) {
	for sid, list := range m.pending {
		kept := list[:0]
		for _, pc := range list {
			if now.Sub(pc.at) <= pendingCandidateTTL {
				kept = append(kept, pc)
			}
		}
		if len(kept) == 0 {
			delete(m.pending, sid)
		} else {
			m.pending[sid] = kept
		}
	}
}

func (m *Manager) closeSession(sessionID string) {
	m.mu.Lock()
	ps := m.sessions[sessionID]
	delete(m.sessions, sessionID)
	delete(m.pending, sessionID)
	m.mu.Unlock()
	if ps != nil {
		ps.close()
	}
}

func (m *Manager) closeAllSessions() {
	m.mu.Lock()
	sessions := m.sessions
	m.sessions = map[string]*peerSession{}
	m.pending = map[string][]pendingCandidate{}
	m.mu.Unlock()
	for _, ps := range sessions {
		ps.close()
	}
}

// ---- peer session ----

type peerSession struct {
	id        string
	manager   *Manager
	pc        *webrtc.PeerConnection
	ctx       context.Context
	cancel    context.CancelFunc
	startedAt time.Time

	lowSignal chan struct{}
	closed    chan struct{}
	closeOnce sync.Once

	dcMu sync.RWMutex
	dc   *webrtc.DataChannel

	sendMu    sync.Mutex
	streamsMu sync.Mutex
	streams   map[uint32]context.CancelFunc

	reqMu       sync.Mutex
	pendingReqs map[uint32]*pendingRequest
}

type pendingRequest struct {
	msg      tunnel.Message
	body     bytes.Buffer
	overflow bool
}

const maxRequestBody = 1024 * 1024

func (ps *peerSession) logConnected() {
	elapsedMs := time.Since(ps.startedAt).Milliseconds()
	local, remote := "unknown", "unknown"
	if sctp := ps.pc.SCTP(); sctp != nil {
		if dtls := sctp.Transport(); dtls != nil {
			if ice := dtls.ICETransport(); ice != nil {
				if pair, err := ice.GetSelectedCandidatePair(); err == nil && pair != nil {
					local = describeCandidate(pair.Local)
					remote = describeCandidate(pair.Remote)
				}
			}
		}
	}
	log.Printf("peer: session=%s connected in %dms pair=%s <-> %s", ps.id, elapsedMs, local, remote)
}

func describeCandidate(c *webrtc.ICECandidate) string {
	if c == nil {
		return "unknown"
	}
	return fmt.Sprintf("%s/%s/%s:%d", c.Typ.String(), c.Protocol.String(), c.Address, c.Port)
}

func (ps *peerSession) attachDataChannel(dc *webrtc.DataChannel) {
	ps.dcMu.Lock()
	ps.dc = dc
	ps.dcMu.Unlock()
	dc.SetBufferedAmountLowThreshold(32 * 1024)
	dc.OnBufferedAmountLow(func() {
		select {
		case ps.lowSignal <- struct{}{}:
		default:
		}
	})
	dc.OnOpen(func() {
		log.Printf("peer: session=%s data channel %q open", ps.id, dc.Label())
	})
	dc.OnClose(func() {
		log.Printf("peer: session=%s data channel closed", ps.id)
		go ps.close()
	})
	dc.OnMessage(func(msg webrtc.DataChannelMessage) {
		ps.handleMessage(msg)
	})
}

func (ps *peerSession) getDC() *webrtc.DataChannel {
	ps.dcMu.RLock()
	defer ps.dcMu.RUnlock()
	return ps.dc
}

func (ps *peerSession) close() {
	ps.closeOnce.Do(func() {
		ps.cancel()
		close(ps.closed)
		ps.reqMu.Lock()
		ps.pendingReqs = map[uint32]*pendingRequest{}
		ps.reqMu.Unlock()
		ps.streamsMu.Lock()
		for _, c := range ps.streams {
			c()
		}
		ps.streams = map[uint32]context.CancelFunc{}
		ps.streamsMu.Unlock()
		if dc := ps.getDC(); dc != nil {
			_ = dc.Close()
		}
		_ = ps.pc.Close()
	})
}

func (ps *peerSession) sendFrame(payload []byte, isString bool) error {
	for {
		select {
		case <-ps.closed:
			return errSessionClosed
		default:
		}
		ps.sendMu.Lock()
		dc := ps.getDC()
		if dc == nil {
			ps.sendMu.Unlock()
			return errNoDataChannel
		}
		if dc.ReadyState() != webrtc.DataChannelStateOpen {
			ps.sendMu.Unlock()
			return errSessionClosed
		}
		if dc.BufferedAmount() <= 128*1024 {
			var err error
			if isString {
				err = dc.SendText(string(payload))
			} else {
				err = dc.Send(payload)
			}
			ps.sendMu.Unlock()
			return err
		}
		ps.sendMu.Unlock()
		select {
		case <-ps.lowSignal:
		case <-ps.closed:
			return errSessionClosed
		case <-time.After(10 * time.Millisecond):
		}
	}
}

func (ps *peerSession) sendJSON(v any) error {
	raw, err := jsonMarshal(v)
	if err != nil {
		return err
	}
	return ps.sendFrame(raw, true)
}

func (ps *peerSession) sendData(stream uint32, payload []byte) error {
	for len(payload) > 0 {
		n := len(payload)
		if n > tunnel.MaxChunk {
			n = tunnel.MaxChunk
		}
		if err := ps.sendFrame(tunnel.EncodeData(stream, payload[:n]), false); err != nil {
			return err
		}
		payload = payload[n:]
	}
	return nil
}

func (ps *peerSession) handleMessage(msg webrtc.DataChannelMessage) {
	if !msg.IsString {
		ps.handleBodyFrame(msg.Data)
		return
	}
	var req tunnel.Message
	if err := jsonUnmarshal(msg.Data, &req); err != nil {
		log.Printf("peer: bad tunnel message: %v", err)
		return
	}
	switch req.Type {
	case "req":
		if req.Stream == 0 {
			return
		}
		if req.HasBody {
			ps.reqMu.Lock()
			ps.pendingReqs[req.Stream] = &pendingRequest{msg: req}
			ps.reqMu.Unlock()
			return
		}
		ps.startStream(req, nil, false)
	case "req_end":
		ps.reqMu.Lock()
		pending := ps.pendingReqs[req.Stream]
		delete(ps.pendingReqs, req.Stream)
		ps.reqMu.Unlock()
		if pending == nil {
			return
		}
		body := append([]byte(nil), pending.body.Bytes()...)
		ps.startStream(pending.msg, body, pending.overflow)
	case "cancel":
		ps.reqMu.Lock()
		delete(ps.pendingReqs, req.Stream)
		ps.reqMu.Unlock()
		ps.streamsMu.Lock()
		if cancel, ok := ps.streams[req.Stream]; ok {
			cancel()
			delete(ps.streams, req.Stream)
		}
		ps.streamsMu.Unlock()
	case "end", "resp", "error":
		// Agent only receives requests; ignore responses from a confused peer.
	default:
		log.Printf("peer: unknown tunnel message type=%q", req.Type)
	}
}

func (ps *peerSession) handleBodyFrame(data []byte) {
	stream, frameType, payload, err := tunnel.DecodeBinary(data)
	if err != nil || frameType != tunnel.FrameData {
		return
	}
	ps.reqMu.Lock()
	pending := ps.pendingReqs[stream]
	if pending != nil {
		if pending.body.Len()+len(payload) > maxRequestBody {
			pending.overflow = true
		} else {
			_, _ = pending.body.Write(payload)
		}
	}
	ps.reqMu.Unlock()
}

func (ps *peerSession) startStream(req tunnel.Message, body []byte, bodyOverflow bool) {
	ctx, cancel := context.WithCancel(ps.ctx)
	ps.streamsMu.Lock()
	if old, ok := ps.streams[req.Stream]; ok {
		old()
	}
	ps.streams[req.Stream] = cancel
	ps.streamsMu.Unlock()

	go func() {
		defer func() {
			ps.streamsMu.Lock()
			delete(ps.streams, req.Stream)
			ps.streamsMu.Unlock()
			cancel()
			if err := ps.sendJSON(tunnel.Message{Type: "end", Stream: req.Stream}); err != nil {
				log.Printf("peer: send end failed session=%s stream=%d: %v", ps.id, req.Stream, err)
			}
		}()

		method := req.Method
		if method == "" {
			method = http.MethodGet
		}
		allowed := false
		switch {
		case strings.HasPrefix(req.Path, "/stream/"):
			allowed = method == http.MethodGet || method == http.MethodHead
		case strings.HasPrefix(req.Path, "/transcode/"):
			allowed = method == http.MethodGet || method == http.MethodPost
		case strings.HasPrefix(req.Path, "/lyrics/"):
			allowed = method == http.MethodGet || method == http.MethodHead ||
				method == http.MethodPut || method == http.MethodPost || method == http.MethodDelete
		}
		if !allowed {
			w := newTunnelWriter(ps, req.Stream)
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		if bodyOverflow {
			w := newTunnelWriter(ps, req.Stream)
			http.Error(w, "request body too large", http.StatusRequestEntityTooLarge)
			return
		}
		var bodyReader *bytes.Reader
		if len(body) > 0 {
			bodyReader = bytes.NewReader(body)
		}
		var r *http.Request
		var err error
		if bodyReader != nil {
			r, err = http.NewRequestWithContext(ctx, method, req.Path, bodyReader)
		} else {
			r, err = http.NewRequestWithContext(ctx, method, req.Path, nil)
		}
		if err != nil {
			w := newTunnelWriter(ps, req.Stream)
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		if bodyReader != nil {
			r.ContentLength = int64(len(body))
		}
		for k, v := range req.Headers {
			r.Header.Set(k, v)
		}
		w := newTunnelWriter(ps, req.Stream)
		ps.manager.streams.ServeHTTP(w, r)
		if !w.headerSent {
			w.WriteHeader(http.StatusInternalServerError)
		}
		if w.err != nil {
			log.Printf("peer: stream=%d session=%s error: %v", req.Stream, ps.id, w.err)
		}
	}()
}

type tunnelWriter struct {
	ps         *peerSession
	stream     uint32
	header     http.Header
	headerSent bool
	status     int
	err        error
}

func newTunnelWriter(ps *peerSession, stream uint32) *tunnelWriter {
	return &tunnelWriter{ps: ps, stream: stream, header: make(http.Header)}
}

func (w *tunnelWriter) Header() http.Header { return w.header }

func (w *tunnelWriter) WriteHeader(status int) {
	if w.headerSent {
		return
	}
	w.headerSent = true
	w.status = status
	headers := make(map[string]string, len(w.header))
	for k, vals := range w.header {
		headers[strings.ToLower(k)] = strings.Join(vals, ", ")
	}
	if err := w.ps.sendJSON(tunnel.Message{
		Type:    "resp",
		Stream:  w.stream,
		Status:  status,
		Headers: headers,
	}); err != nil {
		w.err = err
	}
}

func (w *tunnelWriter) Write(p []byte) (int, error) {
	if !w.headerSent {
		w.WriteHeader(http.StatusOK)
	}
	if len(p) == 0 {
		return 0, w.err
	}
	if w.err != nil {
		return 0, w.err
	}
	if err := w.ps.sendData(w.stream, p); err != nil {
		w.err = err
		return 0, err
	}
	return len(p), nil
}
