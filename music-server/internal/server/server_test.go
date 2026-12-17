package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"music-server/internal/auth"
	"music-server/internal/config"
)

func newLoginTestServer() *Server {
	cfg := &config.Config{
		JWTSecret:   "test-secret",
		TokenTTLSec: 3600,
		Users: []config.UserConfig{
			{Username: "alice", Password: "secret"},
		},
	}
	return &Server{
		cfg:          cfg,
		tokens:       auth.NewTokenManager(cfg.JWTSecret),
		loginLimiter: newLoginLimiter(),
	}
}

func postLogin(s *Server, ip, username, password string) *httptest.ResponseRecorder {
	body := `{"username":"` + username + `","password":"` + password + `"}`
	req := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login", strings.NewReader(body))
	req.RemoteAddr = "127.0.0.1:1234"
	req.Header.Set("X-Real-IP", ip)
	rr := httptest.NewRecorder()
	s.handleLogin(rr, req)
	return rr
}

func TestLoginRateLimitLocksAfterFailures(t *testing.T) {
	s := newLoginTestServer()
	for i := 0; i < loginMaxFailures; i++ {
		rr := postLogin(s, "203.0.113.7", "alice", "wrong")
		if rr.Code != http.StatusUnauthorized {
			t.Fatalf("attempt %d status = %d, want 401", i+1, rr.Code)
		}
	}
	rr := postLogin(s, "203.0.113.7", "alice", "secret")
	if rr.Code != http.StatusTooManyRequests {
		t.Fatalf("locked status = %d, want 429", rr.Code)
	}
	if rr.Header().Get("Retry-After") == "" {
		t.Fatal("missing Retry-After header")
	}
	// 其他来源不受影响。
	other := postLogin(s, "203.0.113.8", "alice", "secret")
	if other.Code != http.StatusOK {
		t.Fatalf("other ip status = %d, want 200", other.Code)
	}
	var payload map[string]any
	if err := json.Unmarshal(other.Body.Bytes(), &payload); err != nil {
		t.Fatal(err)
	}
	if token, _ := payload["token"].(string); token == "" {
		t.Fatalf("login response missing token: %v", payload)
	}
}

func TestLoginLimiterWindowAndReset(t *testing.T) {
	limiter := newLoginLimiter()
	now := time.Unix(1_700_000_000, 0)
	limiter.now = func() time.Time { return now }

	for i := 0; i < loginMaxFailures; i++ {
		if ok, _ := limiter.allow("k"); !ok {
			t.Fatalf("locked too early at %d", i)
		}
		limiter.fail("k")
	}
	ok, retryAfter := limiter.allow("k")
	if ok || retryAfter <= 0 {
		t.Fatalf("allow = %v, retryAfter = %v, want locked", ok, retryAfter)
	}
	now = now.Add(loginLockDuration + time.Second)
	if ok, _ := limiter.allow("k"); !ok {
		t.Fatal("still locked after lock duration")
	}
	limiter.fail("k")
	limiter.reset("k")
	if ok, _ := limiter.allow("k"); !ok {
		t.Fatal("reset should clear lock state")
	}
}

func TestAuthRejectsQueryToken(t *testing.T) {
	s := &Server{
		tokens:         auth.NewTokenManager("secret"),
		agentIDByToken: map[string]string{"agent-token": "agent-1"},
	}
	userHandler := s.userAuth(func(w http.ResponseWriter, r *http.Request, user string) {
		w.WriteHeader(http.StatusOK)
	})
	agentHandler := s.agentAuth(func(w http.ResponseWriter, r *http.Request, agentID string) {
		w.WriteHeader(http.StatusOK)
	})
	token, _, err := s.tokens.Issue("alice", time.Hour)
	if err != nil {
		t.Fatal(err)
	}

	// Query token 不应再被 REST 接口接受。
	req := httptest.NewRequest(http.MethodGet, "/api/v1/agents?token="+token, nil)
	rr := httptest.NewRecorder()
	userHandler(rr, req)
	if rr.Code != http.StatusUnauthorized {
		t.Fatalf("query token status = %d, want 401", rr.Code)
	}
	req = httptest.NewRequest(http.MethodGet, "/api/v1/agents", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rr = httptest.NewRecorder()
	userHandler(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("bearer status = %d, want 200", rr.Code)
	}
	req = httptest.NewRequest(http.MethodGet, "/api/v1/agent/config?token=agent-token", nil)
	rr = httptest.NewRecorder()
	agentHandler(rr, req)
	if rr.Code != http.StatusUnauthorized {
		t.Fatalf("agent query token status = %d, want 401", rr.Code)
	}
}

func TestCORSAndOriginSameOriginOnly(t *testing.T) {
	handler := withCORS(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))

	req := httptest.NewRequest(http.MethodGet, "https://music.example.com/api/v1/agents", nil)
	req.Header.Set("Origin", "https://evil.example")
	rr := httptest.NewRecorder()
	handler.ServeHTTP(rr, req)
	if got := rr.Header().Get("Access-Control-Allow-Origin"); got != "" {
		t.Fatalf("cross-site CORS header = %q, want empty", got)
	}

	req = httptest.NewRequest(http.MethodGet, "https://music.example.com/api/v1/agents", nil)
	req.Header.Set("Origin", "https://music.example.com")
	rr = httptest.NewRecorder()
	handler.ServeHTTP(rr, req)
	if got := rr.Header().Get("Access-Control-Allow-Origin"); got != "https://music.example.com" {
		t.Fatalf("same-origin CORS header = %q", got)
	}

	req = httptest.NewRequest(http.MethodGet, "https://music.example.com/ws/signal", nil)
	if !sameOriginRequest(req) {
		t.Fatal("request without Origin should be allowed (native client)")
	}
	req.Header.Set("Origin", "https://evil.example")
	if sameOriginRequest(req) {
		t.Fatal("cross-site Origin should be rejected")
	}
	req.Header.Set("Origin", "https://music.example.com")
	if !sameOriginRequest(req) {
		t.Fatal("same-origin Origin should be allowed")
	}
}
