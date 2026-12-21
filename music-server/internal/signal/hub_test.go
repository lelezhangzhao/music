package signal

import (
	"testing"
	"time"
)

func TestUpdateAgentNatType(t *testing.T) {
	h := NewHub([]string{"home-music"})
	cands := []PeerCandidate{{Address: "203.0.113.5:61001", Family: "ipv4", Protocol: "udp", Source: "stun"}}
	h.UpdateAgent("home-music", 42, cands, "symmetric")

	st, ok := h.AgentStatus("home-music")
	if !ok {
		t.Fatal("agent status missing")
	}
	if st.NatType != "symmetric" {
		t.Fatalf("NatType = %q, want symmetric", st.NatType)
	}
	if st.LibraryVersion != 42 || len(st.PublicCandidates) != 1 {
		t.Fatalf("status = %+v", st)
	}
	// Empty nat_type must not clear the previous value.
	h.UpdateAgent("home-music", 42, cands, "")
	st, _ = h.AgentStatus("home-music")
	if st.NatType != "symmetric" {
		t.Fatalf("NatType after empty update = %q, want symmetric", st.NatType)
	}
	// Long nat_type is truncated and never panics.
	h.UpdateAgent("home-music", 0, nil, string(make([]byte, 64)))
	st, _ = h.AgentStatus("home-music")
	if len(st.NatType) > 32 {
		t.Fatalf("NatType length = %d, want <= 32", len(st.NatType))
	}
}

func TestCleanupSkipsActiveSessions(t *testing.T) {
	h := NewHub(nil)
	now := time.Now()
	active := &Session{ID: "active", ExpiresAt: now.Add(-time.Minute), app: &wsConn{}}
	idle := &Session{ID: "idle", ExpiresAt: now.Add(-time.Minute)}
	fresh := &Session{ID: "fresh", ExpiresAt: now.Add(time.Minute)}
	h.sessions[active.ID] = active
	h.sessions[idle.ID] = idle
	h.sessions[fresh.ID] = fresh

	h.cleanupExpired(now)

	if _, ok := h.sessions["active"]; !ok {
		t.Fatal("active session (app attached) must not be cleaned up")
	}
	if _, ok := h.sessions["idle"]; ok {
		t.Fatal("idle expired session should be removed")
	}
	if _, ok := h.sessions["fresh"]; !ok {
		t.Fatal("fresh session should be kept")
	}
}

func TestTouchSessionExtendsExpiry(t *testing.T) {
	h := NewHub(nil)
	past := time.Now().Add(-time.Minute)
	s := &Session{ID: "s1", ExpiresAt: past, ttl: 30 * time.Second}
	h.sessions[s.ID] = s
	before := time.Now()
	h.touchSession(s)
	if !s.ExpiresAt.After(before.Add(25 * time.Second)) {
		t.Fatalf("ExpiresAt = %v, want refreshed to ~30s from now", s.ExpiresAt)
	}
	// Session without ttl is left untouched.
	s2 := &Session{ID: "s2", ExpiresAt: past}
	h.touchSession(s2)
	if !s2.ExpiresAt.Equal(past) {
		t.Fatalf("ExpiresAt = %v, want unchanged", s2.ExpiresAt)
	}
	h.touchSession(nil)
}

func TestCreateSessionStoresTTL(t *testing.T) {
	h := NewHub([]string{"home-music"})
	h.agents["home-music"].conn = &wsConn{send: make(chan []byte, 4), done: make(chan struct{})}
	before := time.Now()
	sess, err := h.CreateSession("u1", "home-music", 90*time.Second)
	if err != nil {
		t.Fatalf("CreateSession error: %v", err)
	}
	if sess.ttl != 90*time.Second {
		t.Fatalf("ttl = %s, want 90s", sess.ttl)
	}
	if sess.ExpiresAt.Before(before.Add(89 * time.Second)) {
		t.Fatalf("ExpiresAt = %v, want ~90s from now", sess.ExpiresAt)
	}
	// The agent must have received session_ready.
	select {
	case msg := <-h.agents["home-music"].conn.send:
		if len(msg) == 0 {
			t.Fatal("empty session_ready message")
		}
	default:
		t.Fatal("session_ready not enqueued to agent")
	}
}
