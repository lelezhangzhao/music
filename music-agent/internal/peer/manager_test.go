package peer

import (
	"fmt"
	"testing"
	"time"

	"github.com/pion/webrtc/v4"
)

func TestPendingCandidatesBoundsAndTTL(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	m := &Manager{
		sessions: map[string]*peerSession{},
		pending:  map[string][]pendingCandidate{},
		now:      func() time.Time { return now },
	}

	// 单会话上限：超出部分被丢弃。
	for i := 0; i < pendingCandidateMaxPerSession+10; i++ {
		m.addRemoteCandidate("s1", webrtc.ICECandidateInit{Candidate: fmt.Sprintf("c%d", i)})
	}
	m.mu.Lock()
	got := len(m.pending["s1"])
	m.mu.Unlock()
	if got != pendingCandidateMaxPerSession {
		t.Fatalf("pending per session = %d, want %d", got, pendingCandidateMaxPerSession)
	}

	// 未过期的 candidate 会被正常取出消费。
	m.mu.Lock()
	taken := m.takePendingLocked("s1", now)
	_, exists := m.pending["s1"]
	m.mu.Unlock()
	if len(taken) != pendingCandidateMaxPerSession {
		t.Fatalf("taken = %d, want %d", len(taken), pendingCandidateMaxPerSession)
	}
	if exists {
		t.Fatal("pending queue should be removed after take")
	}

	// 过期 candidate 被丢弃。
	m.addRemoteCandidate("s2", webrtc.ICECandidateInit{Candidate: "old"})
	now = now.Add(pendingCandidateTTL + time.Second)
	m.mu.Lock()
	expired := m.takePendingLocked("s2", now)
	m.mu.Unlock()
	if len(expired) != 0 {
		t.Fatalf("expired candidates taken = %d, want 0", len(expired))
	}

	// 追加新 candidate 时顺带清理同会话过期项。
	m.addRemoteCandidate("s3", webrtc.ICECandidateInit{Candidate: "stale"})
	now = now.Add(pendingCandidateTTL + time.Second)
	m.addRemoteCandidate("s3", webrtc.ICECandidateInit{Candidate: "fresh"})
	m.mu.Lock()
	list := append([]pendingCandidate(nil), m.pending["s3"]...)
	m.mu.Unlock()
	if len(list) != 1 || list[0].init.Candidate != "fresh" {
		t.Fatalf("pending s3 = %+v, want only fresh candidate", list)
	}

	// 全局会话上限：异常会话数不会无限增长。
	for i := 0; i < pendingSessionMax+20; i++ {
		m.addRemoteCandidate(fmt.Sprintf("sess-%d", i), webrtc.ICECandidateInit{Candidate: "x"})
	}
	m.mu.Lock()
	sessions := len(m.pending)
	m.mu.Unlock()
	if sessions > pendingSessionMax {
		t.Fatalf("pending sessions = %d, want <= %d", sessions, pendingSessionMax)
	}
}

func TestPendingCandidatesClearedBySessionClose(t *testing.T) {
	m := &Manager{
		sessions: map[string]*peerSession{},
		pending:  map[string][]pendingCandidate{},
	}
	m.addRemoteCandidate("s1", webrtc.ICECandidateInit{Candidate: "a"})
	m.addRemoteCandidate("s2", webrtc.ICECandidateInit{Candidate: "b"})

	m.closeSession("s1")
	m.mu.Lock()
	remaining := len(m.pending)
	_, s1Exists := m.pending["s1"]
	m.mu.Unlock()
	if s1Exists || remaining != 1 {
		t.Fatalf("pending after closeSession: remaining=%d s1Exists=%v", remaining, s1Exists)
	}

	m.closeAllSessions()
	m.mu.Lock()
	remaining = len(m.pending)
	m.mu.Unlock()
	if remaining != 0 {
		t.Fatalf("pending after closeAllSessions = %d, want 0", remaining)
	}
}
