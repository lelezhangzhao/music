package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"

	"music-server/internal/store"
)

type langTracksResp struct {
	Tracks []store.Track `json:"tracks"`
	Total  int           `json:"total"`
}

func doLibraryGet(t *testing.T, s *Server, token, path string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodGet, path, nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rr := httptest.NewRecorder()
	s.Handler().ServeHTTP(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("GET %s status = %d, body = %s", path, rr.Code, rr.Body.String())
	}
	return rr
}

// seedLangTracks 按 music-agent 的真实写入格式造数据：轻音乐曲目的语种仍写
// 「纯音乐」，只在 tags 上带「轻音乐」派生标签。
func seedLangTracks(t *testing.T, st *store.Store) {
	t.Helper()
	if err := st.Sync("home-music", 1, true, []store.Track{
		{ID: "zh", Title: "情歌", Artist: "歌手甲", Ext: "flac", Lang: "中文", Category: "华语"},
		{ID: "zh2", Title: "恋人", Artist: "歌手乙", Ext: "flac", Lang: "华语", Category: "华语"},
		{ID: "en", Title: "Hello", Artist: "Adele", Ext: "mp3", Lang: "英语", Category: "欧美"},
		{ID: "yue", Title: "海阔天空", Artist: "Beyond", Ext: "mp3", Lang: "粤语", Category: "粤语"},
		{ID: "pure", Title: "钢琴曲", Artist: "群星", Ext: "flac", Lang: "纯音乐", Category: "纯音乐", Tags: []string{"纯音乐"}},
		{ID: "light", Title: "晨雾", Artist: "轻音乐馆", Ext: "flac", Lang: "纯音乐", Category: "纯音乐", Tags: []string{"纯音乐", "轻音乐"}},
	}, nil); err != nil {
		t.Fatalf("seed tracks: %v", err)
	}
}

// TestTracksLangFilterQueryChain 走完整 HTTP 链路校验 lang 查询参数：
// 重复 key 多值 OR、同义写法归一、轻音乐子桶桥接，且不会漏出其它语种的曲目。
func TestTracksLangFilterQueryChain(t *testing.T) {
	s, st, token := newFavoritesTestServer(t)
	seedLangTracks(t, st)

	cases := []struct {
		name  string
		query url.Values
		want  map[string]bool
	}{
		{
			name:  "单值 lang=华语",
			query: url.Values{"lang": {"华语"}},
			want:  map[string]bool{"zh": true, "zh2": true},
		},
		{
			name:  "同义写法 lang=中文 等价华语",
			query: url.Values{"lang": {"中文"}},
			want:  map[string]bool{"zh": true, "zh2": true},
		},
		{
			name:  "多值重复 key 同维度 OR",
			query: url.Values{"lang": {"华语", "粤语"}},
			want:  map[string]bool{"zh": true, "zh2": true, "yue": true},
		},
		{
			name:  "轻音乐来自纯音乐+派生标签",
			query: url.Values{"lang": {"轻音乐"}},
			want:  map[string]bool{"light": true},
		},
		{
			name:  "纯音乐包含轻音乐子桶",
			query: url.Values{"lang": {"纯音乐"}},
			want:  map[string]bool{"pure": true, "light": true},
		},
		{
			name:  "轻音乐与华语同维度 OR",
			query: url.Values{"lang": {"轻音乐", "华语"}},
			want:  map[string]bool{"light": true, "zh": true, "zh2": true},
		},
	}
	for _, tc := range cases {
		rr := doLibraryGet(t, s, token, "/api/v1/library/tracks?"+tc.query.Encode())
		var resp langTracksResp
		if err := json.Unmarshal(rr.Body.Bytes(), &resp); err != nil {
			t.Fatalf("%s decode: %v", tc.name, err)
		}
		if resp.Total != len(tc.want) || len(resp.Tracks) != len(tc.want) {
			t.Fatalf("%s total=%d len=%d, want %d", tc.name, resp.Total, len(resp.Tracks), len(tc.want))
		}
		for _, tr := range resp.Tracks {
			if !tc.want[tr.ID] {
				t.Fatalf("%s returned unexpected track %q (lang=%q)", tc.name, tr.ID, tr.Lang)
			}
		}
	}

	// 语种分面：计数与列表一致，同义写法已折叠成单一入口，
	// 「轻音乐」由纯音乐+派生标签折算而来，纯音乐父桶计数包含轻音乐。
	rr := doLibraryGet(t, s, token, "/api/v1/library/facets?lang="+url.QueryEscape("华语"))
	var facets store.Facets
	if err := json.Unmarshal(rr.Body.Bytes(), &facets); err != nil {
		t.Fatalf("decode facets: %v", err)
	}
	if facets.Total != 2 {
		t.Fatalf("facets total = %d, want 2", facets.Total)
	}
	langCounts := map[string]int{}
	for _, item := range facets.Langs {
		langCounts[item.Value] = item.Count
	}
	if langCounts["华语"] != 2 || langCounts["英语"] != 1 || langCounts["粤语"] != 1 {
		t.Fatalf("langs facet = %v, want 华语=2 英语=1 粤语=1", langCounts)
	}
	if langCounts["纯音乐"] != 2 || langCounts["轻音乐"] != 1 {
		t.Fatalf("langs facet = %v, want 纯音乐=2(含轻音乐) 轻音乐=1", langCounts)
	}
	if _, dup := langCounts["中文"]; dup {
		t.Fatalf("langs facet leaked duplicate bucket 中文: %v", langCounts)
	}
}

// TestTracksLightMusicTagFilter 校验「轻音乐」标签链路：后端无需枚举改造，
// agent 写入 tag 后即可在标签分面与 tag 筛选里使用。
func TestTracksLightMusicTagFilter(t *testing.T) {
	s, st, token := newFavoritesTestServer(t)
	seedLangTracks(t, st)

	rr := doLibraryGet(t, s, token, "/api/v1/library/tracks?tag="+url.QueryEscape("轻音乐"))
	var resp langTracksResp
	if err := json.Unmarshal(rr.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode tracks: %v", err)
	}
	if resp.Total != 1 || len(resp.Tracks) != 1 || resp.Tracks[0].ID != "light" {
		t.Fatalf("tag=轻音乐 got total=%d tracks=%+v, want only light", resp.Total, resp.Tracks)
	}

	rr = doLibraryGet(t, s, token, "/api/v1/library/facets")
	var facets store.Facets
	if err := json.Unmarshal(rr.Body.Bytes(), &facets); err != nil {
		t.Fatalf("decode facets: %v", err)
	}
	found := false
	for _, item := range facets.Tags {
		if item.Value == "轻音乐" && item.Count == 1 {
			found = true
		}
	}
	if !found {
		t.Fatalf("tags facet = %+v, want 轻音乐=1", facets.Tags)
	}
}
