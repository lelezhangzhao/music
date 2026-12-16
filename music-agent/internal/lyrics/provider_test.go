package lyrics

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"music-agent/internal/model"
)

type fakeProvider struct {
	results map[string]*Result
	errs    map[string]error
	calls   int
	last    model.Track
}

func (f *fakeProvider) Fetch(ctx context.Context, track model.Track) (*Result, error) {
	f.calls++
	f.last = track
	if err := f.errs[track.Title]; err != nil {
		return nil, err
	}
	if res, ok := f.results[track.Title]; ok {
		return res, nil
	}
	return &Result{Status: StatusNotFound}, nil
}

func TestLRCLIBProviderSearchAndCandidateSelection(t *testing.T) {
	var paths []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.URL.Path)
		if r.Header.Get("User-Agent") == "" {
			t.Errorf("missing User-Agent header")
		}
		if r.URL.Path == "/api/get" {
			http.NotFound(w, r)
			return
		}
		name := r.URL.Query().Get("track_name")
		if name != "红唇 (Live)" && name != "红唇" {
			t.Errorf("unexpected track_name=%q", name)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`[
			{"id":1,"trackName":"红唇","artistName":"王峰","duration":200,"syncedLyrics":"[00:01.00]第一版"},
			{"id":2,"trackName":"红唇","artistName":"王峰","duration":180,"instrumental":true},
			{"id":3,"trackName":"红唇","artistName":"王峰","duration":181,"syncedLyrics":"[00:01.00]最近时长"}
		]`))
	}))
	defer srv.Close()

	p := newLRCLIBProvider(srv.URL, time.Millisecond, srv.Client())
	res, err := p.Fetch(context.Background(), model.Track{
		Title: "红唇 (Live)", Artist: "王峰", Artists: []string{"王峰"}, Duration: 180,
	})
	if err != nil {
		t.Fatalf("Fetch error: %v", err)
	}
	if res.Status != StatusOK || !res.Synced || len(res.Lines) != 1 || res.Lines[0].Text != "最近时长" {
		t.Fatalf("unexpected result: %#v", res)
	}
	sawGet, sawSearch := false, false
	for _, p := range paths {
		switch p {
		case "/api/get":
			sawGet = true
		case "/api/search":
			sawSearch = true
		}
	}
	if !sawGet || !sawSearch {
		t.Fatalf("expected both /api/get and /api/search, got paths: %#v", paths)
	}
}

func TestLRCLIBProviderPlainSearchWhenDurationUnknown(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/search" {
			t.Errorf("unexpected path %q", r.URL.Path)
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`[{"id":1,"trackName":"歌","artistName":"人","plainLyrics":"第一行\n第二行"}]`))
	}))
	defer srv.Close()
	p := newLRCLIBProvider(srv.URL, time.Millisecond, srv.Client())
	res, err := p.Fetch(context.Background(), model.Track{Title: "歌", Artist: "人"})
	if err != nil {
		t.Fatalf("Fetch error: %v", err)
	}
	if res.Status != StatusOK || res.Synced || len(res.Lines) != 2 {
		t.Fatalf("unexpected result: %#v", res)
	}
}

func TestLRCLIBProviderRateLimited(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "too many requests", http.StatusTooManyRequests)
	}))
	defer srv.Close()
	p := newLRCLIBProvider(srv.URL, time.Millisecond, srv.Client())
	_, err := p.Fetch(context.Background(), model.Track{Title: "歌", Artist: "人"})
	if !errors.Is(err, ErrRateLimited) {
		t.Fatalf("expected ErrRateLimited, got %v", err)
	}
}

func TestPickBestLrclibCandidate(t *testing.T) {
	items := []lrclibItem{
		{ID: 1, PlainLyrics: "plain"},
		{ID: 2, SyncedLyrics: "[00:01.00]a", Instrumental: true},
		{ID: 3, SyncedLyrics: "[00:01.00]b", Duration: 250},
		{ID: 4, SyncedLyrics: "[00:01.00]c", Duration: 181},
	}
	best := pickBestLrclibCandidate(items, 180)
	if best == nil || best.ID != 4 {
		t.Fatalf("expected candidate 4, got %#v", best)
	}
	if best := pickBestLrclibCandidate(nil, 180); best != nil {
		t.Fatalf("expected nil for empty items, got %#v", best)
	}
	onlyInstrumental := pickBestLrclibCandidate([]lrclibItem{{ID: 9, Instrumental: true}}, 0)
	if onlyInstrumental == nil || onlyInstrumental.ID != 9 {
		t.Fatalf("expected instrumental fallback, got %#v", onlyInstrumental)
	}
}

func TestBuildQueries(t *testing.T) {
	track := model.Track{
		Title:   "红唇 (Live)",
		Artist:  "王峰/李四",
		Artists: []string{"王峰", "李四"},
	}
	queries := buildQueries(track)
	if len(queries) != 3 {
		t.Fatalf("expected 3 queries, got %#v", queries)
	}
	if queries[0] != (lyricsQuery{Title: "红唇 (Live)", Artist: "王峰/李四"}) {
		t.Fatalf("query0 = %#v", queries[0])
	}
	if queries[1] != (lyricsQuery{Title: "红唇", Artist: "王峰/李四"}) {
		t.Fatalf("query1 = %#v", queries[1])
	}
	if queries[2] != (lyricsQuery{Title: "红唇 (Live)", Artist: "王峰"}) {
		t.Fatalf("query2 = %#v", queries[2])
	}
}

func TestResultFromItemPrefersSynced(t *testing.T) {
	res := resultFromItem(lrclibItem{
		TrackName:    "歌",
		ArtistName:   "人",
		SyncedLyrics: "[00:01.00]同步",
		PlainLyrics:  "纯文本",
	})
	if res == nil || res.Status != StatusOK || !res.Synced || len(res.Lines) != 1 || res.Lines[0].Text != "同步" {
		t.Fatalf("unexpected synced result: %#v", res)
	}
	res = resultFromItem(lrclibItem{TrackName: "歌", ArtistName: "人", PlainLyrics: "纯文本\n第二行"})
	if res == nil || res.Synced || len(res.Lines) != 2 {
		t.Fatalf("unexpected plain result: %#v", res)
	}
	if res := resultFromItem(lrclibItem{TrackName: "歌", Instrumental: true}); res == nil || res.Status != StatusInstrumental {
		t.Fatalf("unexpected instrumental result: %#v", res)
	}
	if res := resultFromItem(lrclibItem{TrackName: "空"}); res != nil {
		t.Fatalf("expected nil result, got %#v", res)
	}
}

func TestCleanTitleAndPrimaryArtist(t *testing.T) {
	if got := cleanTitle("  晴天 [Live] （伴奏） "); got != "晴天" {
		t.Fatalf("cleanTitle = %q", got)
	}
	if got := primaryArtist(model.Track{Artist: "周杰伦 feat. 某某"}); got != "周杰伦" {
		t.Fatalf("primaryArtist = %q", got)
	}
	if got := primaryArtist(model.Track{Artist: "A, B", Artists: []string{"A", "B"}}); got != "A" {
		t.Fatalf("primaryArtist with Artists = %q", got)
	}
	if got := cleanTitle("   "); got != "" {
		t.Fatalf("cleanTitle blank = %q", got)
	}
	if got := cleanTitle("[Live]"); got != "[Live]" {
		t.Fatalf("cleanTitle fallback = %q", got)
	}
}
