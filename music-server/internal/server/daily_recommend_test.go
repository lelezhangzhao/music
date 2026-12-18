package server

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"music-server/internal/auth"
	"music-server/internal/config"
	"music-server/internal/signal"
	"music-server/internal/store"
)

type dailyRecommendResp struct {
	Date   string        `json:"date"`
	Tracks []store.Track `json:"tracks"`
	Total  int           `json:"total"`
}

type dailyRecommendErr struct {
	Error   string `json:"error"`
	Message string `json:"message"`
}

func newDailyRecommendTestServer(t *testing.T) (*Server, *store.Store, string) {
	t.Helper()
	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	cfg := &config.Config{
		JWTSecret:   "test-secret",
		TokenTTLSec: 3600,
		Agents:      []config.AgentConfig{{ID: "home-music"}},
		Users:       []config.UserConfig{{Username: "alice", Password: "secret"}},
	}
	s := New(cfg, st, signal.NewHub([]string{"home-music"}))
	token, _, err := auth.NewTokenManager("test-secret").Issue("alice", time.Hour)
	if err != nil {
		t.Fatalf("issue token: %v", err)
	}
	return s, st, token
}

func seedDailyRecommendTracks(t *testing.T, st *store.Store, n int) {
	t.Helper()
	tracks := make([]store.Track, 0, n)
	for i := 0; i < n; i++ {
		artist := fmt.Sprintf("歌手 %02d", i)
		tracks = append(tracks, store.Track{
			ID:       fmt.Sprintf("tr-%03d", i),
			Title:    fmt.Sprintf("歌曲 %02d", i),
			Artist:   artist,
			Album:    fmt.Sprintf("专辑 %d", i%4),
			Ext:      "mp3",
			Size:     1024 + int64(i),
			Mtime:    1700000000 + int64(i),
			Duration: 180 + float64(i%30),
			Lang:     "华语",
			Category: "华语",
			Artists:  []string{artist},
			Genre:    "Pop",
			Year:     2000 + i%20,
			Tags:     []string{fmt.Sprintf("tag-%d", i%5)},
		})
	}
	if err := st.Sync("home-music", 1, true, tracks, nil); err != nil {
		t.Fatalf("seed sync: %v", err)
	}
	if err := st.UpdateUserTags("alice", "home-music", []string{"tr-000", "tr-001", "tr-002"}, []string{"喜欢"}, nil); err != nil {
		t.Fatalf("seed user tags: %v", err)
	}
}

func dailyRecommendBody(t *testing.T, payload map[string]any) string {
	t.Helper()
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal request body: %v", err)
	}
	return string(raw)
}

func doDailyRecommend(s *Server, token, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodPost, "/api/v1/recommend/daily", strings.NewReader(body))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	req.Header.Set("Content-Type", "application/json")
	rr := httptest.NewRecorder()
	s.Handler().ServeHTTP(rr, req)
	return rr
}

func decodeDailyRecommend(t *testing.T, rr *httptest.ResponseRecorder, dst any) {
	t.Helper()
	if err := json.Unmarshal(rr.Body.Bytes(), dst); err != nil {
		t.Fatalf("decode response %q: %v", rr.Body.String(), err)
	}
}

func TestDailyRecommendUnauthorized(t *testing.T) {
	s, _, _ := newDailyRecommendTestServer(t)
	for _, token := range []string{"", "not-a-valid-token"} {
		rr := doDailyRecommend(s, token, `{"date":"2026-12-18"}`)
		if rr.Code != http.StatusUnauthorized {
			t.Fatalf("token=%q status = %d, want 401", token, rr.Code)
		}
		var e dailyRecommendErr
		decodeDailyRecommend(t, rr, &e)
		if e.Error != "unauthorized" {
			t.Fatalf("token=%q error code = %q, want unauthorized", token, e.Error)
		}
	}
}

func TestDailyRecommendBadRequest(t *testing.T) {
	s, _, token := newDailyRecommendTestServer(t)

	// 非法 JSON。
	rr := doDailyRecommend(s, token, `{"date":`)
	if rr.Code != http.StatusBadRequest {
		t.Fatalf("invalid json status = %d, want 400", rr.Code)
	}
	var e dailyRecommendErr
	decodeDailyRecommend(t, rr, &e)
	if e.Error != "bad_request" {
		t.Fatalf("invalid json error = %q, want bad_request", e.Error)
	}

	// 非法 date。
	for _, date := range []string{"2026-13-40", "2026-1-5", "not-a-date", "2026-12-18T00:00:00"} {
		body := dailyRecommendBody(t, map[string]any{"date": date})
		rr := doDailyRecommend(s, token, body)
		if rr.Code != http.StatusBadRequest {
			t.Fatalf("date=%q status = %d, want 400", date, rr.Code)
		}
		var e dailyRecommendErr
		decodeDailyRecommend(t, rr, &e)
		if e.Error != "bad_request" || e.Message != "date must be YYYY-MM-DD" {
			t.Fatalf("date=%q error = %+v, want bad_request / date must be YYYY-MM-DD", date, e)
		}
	}
}

func TestDailyRecommendAgentUnknown(t *testing.T) {
	s, _, token := newDailyRecommendTestServer(t)
	body := dailyRecommendBody(t, map[string]any{"agent_id": "no-such-agent", "date": "2026-12-18"})
	rr := doDailyRecommend(s, token, body)
	if rr.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", rr.Code)
	}
	var e dailyRecommendErr
	decodeDailyRecommend(t, rr, &e)
	if e.Error != "agent_unknown" || e.Message != "unknown agent" {
		t.Fatalf("error = %+v, want agent_unknown / unknown agent", e)
	}
}

func TestDailyRecommendContract(t *testing.T) {
	s, st, token := newDailyRecommendTestServer(t)
	seedDailyRecommendTracks(t, st, 40)

	body := dailyRecommendBody(t, map[string]any{
		"date":  "2026-12-18",
		"limit": 30,
		"profile": map[string]any{
			"langs": map[string]float64{"华语": 1},
			"tags":  map[string]float64{"tag-0": 0.5},
		},
	})

	// agent_id 缺省走默认 agent。
	rr := doDailyRecommend(s, token, body)
	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rr.Code, rr.Body.String())
	}
	var resp dailyRecommendResp
	decodeDailyRecommend(t, rr, &resp)
	if resp.Date != "2026-12-18" {
		t.Fatalf("date = %q, want 2026-12-18", resp.Date)
	}
	if len(resp.Tracks) != 30 || resp.Total != 30 {
		t.Fatalf("len(tracks)=%d total=%d, want 30/30", len(resp.Tracks), resp.Total)
	}
	seen := make(map[string]bool, len(resp.Tracks))
	for _, tr := range resp.Tracks {
		if tr.ID == "" || tr.Title == "" || tr.Artist == "" {
			t.Fatalf("track missing id/title/artist: %+v", tr)
		}
		if seen[tr.ID] {
			t.Fatalf("duplicate track id %q", tr.ID)
		}
		seen[tr.ID] = true
		if len(tr.Artists) == 0 || len(tr.Tags) == 0 {
			t.Fatalf("track %s children not assembled: artists=%v tags=%v", tr.ID, tr.Artists, tr.Tags)
		}
	}

	// 同参数重复请求结果序列一致（确定性）。
	rr2 := doDailyRecommend(s, token, body)
	if rr2.Code != http.StatusOK {
		t.Fatalf("second status = %d", rr2.Code)
	}
	var resp2 dailyRecommendResp
	decodeDailyRecommend(t, rr2, &resp2)
	if len(resp2.Tracks) != len(resp.Tracks) {
		t.Fatalf("second len = %d, want %d", len(resp2.Tracks), len(resp.Tracks))
	}
	for i := range resp.Tracks {
		if resp.Tracks[i].ID != resp2.Tracks[i].ID {
			t.Fatalf("non-deterministic at %d: %s vs %s", i, resp.Tracks[i].ID, resp2.Tracks[i].ID)
		}
	}

	// 显式 agent_id 同样可用。
	explicit := dailyRecommendBody(t, map[string]any{"agent_id": "home-music", "date": "2026-12-18"})
	rr3 := doDailyRecommend(s, token, explicit)
	if rr3.Code != http.StatusOK {
		t.Fatalf("explicit agent status = %d, body = %s", rr3.Code, rr3.Body.String())
	}
	var resp3 dailyRecommendResp
	decodeDailyRecommend(t, rr3, &resp3)
	if resp3.Date != "2026-12-18" || resp3.Total != len(resp3.Tracks) || resp3.Total != 30 {
		t.Fatalf("explicit agent resp = date:%q total:%d len:%d", resp3.Date, resp3.Total, len(resp3.Tracks))
	}
}

func TestDailyRecommendLimit(t *testing.T) {
	s, st, token := newDailyRecommendTestServer(t)
	seedDailyRecommendTracks(t, st, 150)

	// limit: 5 → 5 首。
	body := dailyRecommendBody(t, map[string]any{"date": "2026-12-18", "limit": 5})
	rr := doDailyRecommend(s, token, body)
	if rr.Code != http.StatusOK {
		t.Fatalf("limit 5 status = %d, body = %s", rr.Code, rr.Body.String())
	}
	var resp dailyRecommendResp
	decodeDailyRecommend(t, rr, &resp)
	if len(resp.Tracks) != 5 || resp.Total != 5 {
		t.Fatalf("limit 5: len=%d total=%d, want 5/5", len(resp.Tracks), resp.Total)
	}

	// limit <= 0 → 30。
	body = dailyRecommendBody(t, map[string]any{"date": "2026-12-18", "limit": -3})
	rr = doDailyRecommend(s, token, body)
	if rr.Code != http.StatusOK {
		t.Fatalf("limit -3 status = %d", rr.Code)
	}
	resp = dailyRecommendResp{}
	decodeDailyRecommend(t, rr, &resp)
	if len(resp.Tracks) != 30 || resp.Total != 30 {
		t.Fatalf("limit -3: len=%d total=%d, want 30/30", len(resp.Tracks), resp.Total)
	}

	// limit > 100 → clamp 到 100。
	body = dailyRecommendBody(t, map[string]any{"date": "2026-12-18", "limit": 500})
	rr = doDailyRecommend(s, token, body)
	if rr.Code != http.StatusOK {
		t.Fatalf("limit 500 status = %d", rr.Code)
	}
	resp = dailyRecommendResp{}
	decodeDailyRecommend(t, rr, &resp)
	if len(resp.Tracks) != 100 || resp.Total != 100 {
		t.Fatalf("limit 500: len=%d total=%d, want 100/100", len(resp.Tracks), resp.Total)
	}
}

func TestDailyRecommendDefaultDate(t *testing.T) {
	s, st, token := newDailyRecommendTestServer(t)
	seedDailyRecommendTracks(t, st, 5)

	before := time.Now().Format("2006-01-02")
	rr := doDailyRecommend(s, token, `{}`)
	after := time.Now().Format("2006-01-02")
	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rr.Code, rr.Body.String())
	}
	var resp dailyRecommendResp
	decodeDailyRecommend(t, rr, &resp)
	if resp.Date != before && resp.Date != after {
		t.Fatalf("default date = %q, want today (%q..%q)", resp.Date, before, after)
	}
	if resp.Total != 5 || len(resp.Tracks) != 5 {
		t.Fatalf("small pool: total=%d len=%d, want 5/5", resp.Total, len(resp.Tracks))
	}
}

func TestDailyRecommendEmptyLibrary(t *testing.T) {
	s, _, token := newDailyRecommendTestServer(t)
	rr := doDailyRecommend(s, token, `{"date":"2026-12-18"}`)
	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rr.Code, rr.Body.String())
	}
	raw := rr.Body.String()
	if !strings.Contains(raw, `"tracks":[]`) {
		t.Fatalf("empty library body = %s, want \"tracks\":[] (non-null)", raw)
	}
	var resp dailyRecommendResp
	decodeDailyRecommend(t, rr, &resp)
	if resp.Total != 0 || len(resp.Tracks) != 0 {
		t.Fatalf("empty library: total=%d len=%d, want 0/0", resp.Total, len(resp.Tracks))
	}
	if resp.Date != "2026-12-18" {
		t.Fatalf("date = %q, want 2026-12-18", resp.Date)
	}
}

func TestDailyRecommendExcludeIDs(t *testing.T) {
	s, st, token := newDailyRecommendTestServer(t)
	seedDailyRecommendTracks(t, st, 70)
	profile := map[string]any{"langs": map[string]float64{"华语": 1}}

	first := dailyRecommendBody(t, map[string]any{
		"date":    "2026-12-18",
		"limit":   30,
		"profile": profile,
	})
	rr := doDailyRecommend(s, token, first)
	if rr.Code != http.StatusOK {
		t.Fatalf("first status = %d, body = %s", rr.Code, rr.Body.String())
	}
	var firstResp dailyRecommendResp
	decodeDailyRecommend(t, rr, &firstResp)
	if len(firstResp.Tracks) != 30 {
		t.Fatalf("first len = %d, want 30", len(firstResp.Tracks))
	}
	exclude := make([]string, 0, len(firstResp.Tracks))
	excluded := make(map[string]bool, len(firstResp.Tracks))
	for _, tr := range firstResp.Tracks {
		exclude = append(exclude, tr.ID)
		excluded[tr.ID] = true
	}

	second := dailyRecommendBody(t, map[string]any{
		"date":        "2026-12-18",
		"limit":       30,
		"profile":     profile,
		"exclude_ids": exclude,
	})
	rr = doDailyRecommend(s, token, second)
	if rr.Code != http.StatusOK {
		t.Fatalf("second status = %d, body = %s", rr.Code, rr.Body.String())
	}
	var secondResp dailyRecommendResp
	decodeDailyRecommend(t, rr, &secondResp)
	if len(secondResp.Tracks) != 30 || secondResp.Total != 30 {
		t.Fatalf("second len=%d total=%d, want 30/30", len(secondResp.Tracks), secondResp.Total)
	}
	for _, tr := range secondResp.Tracks {
		if excluded[tr.ID] {
			t.Fatalf("excluded id %s appeared in second response", tr.ID)
		}
	}
}
