package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"music-server/internal/auth"
	"music-server/internal/config"
	"music-server/internal/signal"
	"music-server/internal/store"
)

type favoritesResp struct {
	Favorites []store.Track `json:"favorites"`
	Total     int           `json:"total"`
	AgentID   string        `json:"agent_id"`
}

type favoritesErr struct {
	Error   string `json:"error"`
	Message string `json:"message"`
}

func newFavoritesTestServer(t *testing.T) (*Server, *store.Store, string) {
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
		Users:       []config.UserConfig{{Username: "alice", Password: "secret"}, {Username: "bob", Password: "secret"}},
	}
	s := New(cfg, st, signal.NewHub([]string{"home-music"}))
	token, _, err := auth.NewTokenManager("test-secret").Issue("alice", time.Hour)
	if err != nil {
		t.Fatalf("issue token: %v", err)
	}
	return s, st, token
}

func seedFavoritesTracks(t *testing.T, st *store.Store) {
	t.Helper()
	if err := st.Sync("home-music", 1, true, []store.Track{
		{ID: "a", Title: "A", Artist: "歌手", Ext: "mp3", Artists: []string{"甲"}, Tags: []string{"流行"}},
		{ID: "b", Title: "B", Artist: "歌手", Ext: "flac"},
	}, nil); err != nil {
		t.Fatalf("seed tracks: %v", err)
	}
}

func doFavoritesGet(s *Server, token, agentID string) *httptest.ResponseRecorder {
	path := "/api/v1/library/favorites"
	if agentID != "" {
		path += "?agent_id=" + url.QueryEscape(agentID)
	}
	req := httptest.NewRequest(http.MethodGet, path, nil)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rr := httptest.NewRecorder()
	s.Handler().ServeHTTP(rr, req)
	return rr
}

func doSetFavorite(s *Server, token, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodPost, "/api/v1/library/favorites", strings.NewReader(body))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	req.Header.Set("Content-Type", "application/json")
	rr := httptest.NewRecorder()
	s.Handler().ServeHTTP(rr, req)
	return rr
}

func decodeFavorites(t *testing.T, rr *httptest.ResponseRecorder, dst any) {
	t.Helper()
	if err := json.Unmarshal(rr.Body.Bytes(), dst); err != nil {
		t.Fatalf("decode response %q: %v", rr.Body.String(), err)
	}
}

func TestFavoritesUnauthorized(t *testing.T) {
	s, _, _ := newFavoritesTestServer(t)
	for _, token := range []string{"", "not-a-valid-token"} {
		rr := doFavoritesGet(s, token, "")
		if rr.Code != http.StatusUnauthorized {
			t.Fatalf("GET token=%q status = %d, want 401", token, rr.Code)
		}
		var e favoritesErr
		decodeFavorites(t, rr, &e)
		if e.Error != "unauthorized" {
			t.Fatalf("GET token=%q error = %q, want unauthorized", token, e.Error)
		}
		rr = doSetFavorite(s, token, `{"track_id":"a","favorite":true}`)
		if rr.Code != http.StatusUnauthorized {
			t.Fatalf("POST token=%q status = %d, want 401", token, rr.Code)
		}
	}
}

func TestFavoritesValidation(t *testing.T) {
	s, _, token := newFavoritesTestServer(t)
	seedFavoritesTracks(t, s.store)

	cases := []struct {
		name string
		body string
		code int
		err  string
	}{
		{name: "invalid json", body: `{"track_id":`, code: http.StatusBadRequest, err: "bad_request"},
		{name: "missing track_id", body: `{"favorite":true}`, code: http.StatusBadRequest, err: "bad_request"},
		{name: "blank track_id", body: `{"track_id":"   ","favorite":true}`, code: http.StatusBadRequest, err: "bad_request"},
		{name: "missing favorite", body: `{"track_id":"a"}`, code: http.StatusBadRequest, err: "bad_request"},
		{name: "unknown agent", body: `{"agent_id":"no-such-agent","track_id":"a","favorite":true}`, code: http.StatusNotFound, err: "agent_unknown"},
		{name: "track id mismatch", body: `{"track_id":"a","favorite":true,"track":{"id":"b","title":"X"}}`, code: http.StatusBadRequest, err: "bad_request"},
	}
	for _, tc := range cases {
		rr := doSetFavorite(s, token, tc.body)
		if rr.Code != tc.code {
			t.Fatalf("%s status = %d, want %d (body=%s)", tc.name, rr.Code, tc.code, rr.Body.String())
		}
		var e favoritesErr
		decodeFavorites(t, rr, &e)
		if e.Error != tc.err {
			t.Fatalf("%s error = %q, want %q", tc.name, e.Error, tc.err)
		}
	}

	rr := doFavoritesGet(s, token, "no-such-agent")
	if rr.Code != http.StatusNotFound {
		t.Fatalf("GET unknown agent status = %d, want 404", rr.Code)
	}
	var e favoritesErr
	decodeFavorites(t, rr, &e)
	if e.Error != "agent_unknown" {
		t.Fatalf("GET unknown agent error = %q, want agent_unknown", e.Error)
	}
}

func TestFavoritesContract(t *testing.T) {
	s, st, token := newFavoritesTestServer(t)
	seedFavoritesTracks(t, st)

	// 初始为空列表。
	rr := doFavoritesGet(s, token, "")
	if rr.Code != http.StatusOK {
		t.Fatalf("initial GET status = %d, body = %s", rr.Code, rr.Body.String())
	}
	var empty favoritesResp
	decodeFavorites(t, rr, &empty)
	if empty.Favorites == nil || len(empty.Favorites) != 0 || empty.Total != 0 || empty.AgentID != "home-music" {
		t.Fatalf("initial favorites = %+v, want empty non-nil for home-music", empty)
	}

	for _, body := range []string{
		`{"track_id":"a","favorite":true,"track":{"id":"a","title":"A客户端","artist":"歌手","ext":"mp3","size":11,"mtime":22,"artists":["甲"]}}`,
		`{"agent_id":"home-music","track_id":"a","favorite":true}`,
		`{"track_id":"b","favorite":true}`,
		`{"track_id":" b ","favorite":true}`,
	} {
		rr := doSetFavorite(s, token, body)
		if rr.Code != http.StatusOK {
			t.Fatalf("set favorite %s status = %d body = %s", body, rr.Code, rr.Body.String())
		}
	}

	rr = doFavoritesGet(s, token, "")
	if rr.Code != http.StatusOK {
		t.Fatalf("GET status = %d, body = %s", rr.Code, rr.Body.String())
	}
	var resp favoritesResp
	decodeFavorites(t, rr, &resp)
	if resp.Total != 2 || len(resp.Favorites) != 2 || resp.Favorites[0].ID != "a" || resp.Favorites[1].ID != "b" {
		t.Fatalf("favorites = %+v, want ordered [a b]", resp)
	}
	a := resp.Favorites[0]
	if a.Title != "A" || len(a.Artists) != 1 || a.Artists[0] != "甲" || len(a.Tags) != 1 || a.Tags[0] != "流行" {
		t.Fatalf("favorite track children not assembled: %+v", a)
	}

	// 曲库 reset 移除 a 后，收藏仍按提交的元数据快照返回（供客户端对账映射旧 ID），顺序不变。
	if err := st.Sync("home-music", 2, true, []store.Track{
		{ID: "b", Title: "B", Artist: "歌手", Ext: "flac"},
	}, nil); err != nil {
		t.Fatalf("reset catalog: %v", err)
	}
	rr = doFavoritesGet(s, token, "")
	if rr.Code != http.StatusOK {
		t.Fatalf("GET after reset status = %d, body = %s", rr.Code, rr.Body.String())
	}
	var fallback favoritesResp
	decodeFavorites(t, rr, &fallback)
	if fallback.Total != 2 || len(fallback.Favorites) != 2 || fallback.Favorites[0].ID != "a" || fallback.Favorites[1].ID != "b" {
		t.Fatalf("favorites after reset = %+v, want [a b]", fallback)
	}
	fa := fallback.Favorites[0]
	if fa.Title != "A客户端" || fa.Size != 11 || fa.Mtime != 22 || len(fa.Artists) != 1 || fa.Artists[0] != "甲" {
		t.Fatalf("missing track snapshot fallback = %+v", fa)
	}

	// 取消收藏只移除目标曲目。
	rr = doSetFavorite(s, token, `{"track_id":"a","favorite":false}`)
	if rr.Code != http.StatusOK {
		t.Fatalf("unfavorite status = %d, body = %s", rr.Code, rr.Body.String())
	}
	rr = doSetFavorite(s, token, `{"track_id":"not-exist","favorite":false}`)
	if rr.Code != http.StatusOK {
		t.Fatalf("unfavorite missing status = %d, want 200 idempotent", rr.Code)
	}
	rr = doFavoritesGet(s, token, "")
	var after favoritesResp
	decodeFavorites(t, rr, &after)
	if after.Total != 1 || len(after.Favorites) != 1 || after.Favorites[0].ID != "b" {
		t.Fatalf("favorites after remove = %+v, want [b]", after)
	}

	// 收藏按用户隔离。
	bobToken, _, err := auth.NewTokenManager("test-secret").Issue("bob", time.Hour)
	if err != nil {
		t.Fatalf("issue bob token: %v", err)
	}
	rr = doFavoritesGet(s, bobToken, "")
	var bob favoritesResp
	decodeFavorites(t, rr, &bob)
	if rr.Code != http.StatusOK || bob.Favorites == nil || bob.Total != 0 {
		t.Fatalf("bob favorites = %+v status = %d, want empty", bob, rr.Code)
	}
}
