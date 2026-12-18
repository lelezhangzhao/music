package lyrics

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"music-agent/internal/library"
)

type testEnv struct {
	root     string
	lib      *library.Library
	provider *fakeProvider
	store    *Store
	service  *Service
	handler  *Handler
	id       string
}

func newTestEnv(t *testing.T) *testEnv {
	t.Helper()
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "1_红唇 - 王峰.mp3"), []byte("not audio"), 0o644); err != nil {
		t.Fatal(err)
	}
	lib, err := library.Open(root, filepath.Join(t.TempDir(), "library.db"), "")
	if err != nil {
		t.Fatalf("open library: %v", err)
	}
	t.Cleanup(func() { _ = lib.Close() })
	if _, err := lib.Scan(); err != nil {
		t.Fatalf("scan: %v", err)
	}
	tracks := lib.AllTracks()
	if len(tracks) != 1 {
		t.Fatalf("expected 1 track, got %d", len(tracks))
	}
	provider := &fakeProvider{
		results: map[string]*Result{
			"红唇": {
				Status:        StatusOK,
				Synced:        true,
				Lines:         []Line{{TimeMs: 1000, Text: "第一句"}, {TimeMs: 2000, Text: "第二句"}},
				MatchedTitle:  "红唇",
				MatchedArtist: "王峰",
			},
		},
		errs: map[string]error{},
	}
	store := NewStore(lib.DB())
	service := NewService(lib, store, provider)
	return &testEnv{
		root:     root,
		lib:      lib,
		provider: provider,
		store:    store,
		service:  service,
		handler:  NewHandler(service),
		id:       tracks[0].ID,
	}
}

func (e *testEnv) do(method, target, body string, headers map[string]string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, target, strings.NewReader(body))
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	e.handler.ServeHTTP(rec, req)
	return rec
}

func TestStoreVersioningAndETag(t *testing.T) {
	env := newTestEnv(t)
	ctx := context.Background()
	if rec, err := env.store.Get(ctx, env.id); err != nil || rec != nil {
		t.Fatalf("expected nil record, got rec=%#v err=%v", rec, err)
	}
	first, err := env.store.Put(ctx, &Record{
		TrackID: env.id, Status: StatusOK, Source: SourceLRCLIB, Synced: true,
		Lines: []Line{{TimeMs: 1, Text: "a"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if first.Version != 1 || first.ETag != `"`+env.id+`-1"` {
		t.Fatalf("unexpected first record: %#v", first)
	}
	second, err := env.store.Put(ctx, &Record{
		TrackID: env.id, Status: StatusOK, Source: SourceManual, Synced: false,
		Lines: []Line{{Text: "b"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if second.Version != 2 || second.ETag != `"`+env.id+`-2"` {
		t.Fatalf("unexpected second record: %#v", second)
	}
	counts, manual, err := env.store.Counts(ctx)
	if err != nil || counts[StatusOK] != 1 || manual != 1 {
		t.Fatalf("unexpected counts=%v manual=%d err=%v", counts, manual, err)
	}
	if err := env.store.Delete(ctx, env.id); err != nil {
		t.Fatal(err)
	}
	if rec, err := env.store.Get(ctx, env.id); err != nil || rec != nil {
		t.Fatalf("expected deleted record, got rec=%#v err=%v", rec, err)
	}
}

func TestHandlerGetConditionalRefreshManualDelete(t *testing.T) {
	env := newTestEnv(t)

	res := env.do(http.MethodGet, "/lyrics/"+env.id, "", nil)
	if res.Code != http.StatusOK {
		t.Fatalf("GET status=%d body=%s", res.Code, res.Body.String())
	}
	etag := res.Header().Get("ETag")
	if etag != `"`+env.id+`-1"` {
		t.Fatalf("unexpected ETag=%q", etag)
	}
	var rec Record
	if err := json.Unmarshal(res.Body.Bytes(), &rec); err != nil {
		t.Fatal(err)
	}
	if rec.Status != StatusOK || rec.Source != SourceLRCLIB || len(rec.Lines) != 2 {
		t.Fatalf("unexpected record: %#v", rec)
	}
	if env.provider.calls != 1 {
		t.Fatalf("provider calls=%d", env.provider.calls)
	}

	res = env.do(http.MethodGet, "/lyrics/"+env.id, "", map[string]string{"If-None-Match": etag})
	if res.Code != http.StatusNotModified || res.Body.Len() != 0 {
		t.Fatalf("expected 304 empty, got %d body=%q", res.Code, res.Body.String())
	}
	if env.provider.calls != 1 {
		t.Fatalf("304 must not refetch, calls=%d", env.provider.calls)
	}

	res = env.do(http.MethodGet, "/lyrics/"+env.id+"?refresh=1", "", map[string]string{"If-None-Match": etag})
	if res.Code != http.StatusOK {
		t.Fatalf("refresh status=%d body=%s", res.Code, res.Body.String())
	}
	if env.provider.calls != 2 {
		t.Fatalf("refresh should refetch, calls=%d", env.provider.calls)
	}
	if err := json.Unmarshal(res.Body.Bytes(), &rec); err != nil {
		t.Fatal(err)
	}
	if rec.Version != 2 || rec.ETag != `"`+env.id+`-2"` {
		t.Fatalf("unexpected refreshed record: %#v", rec)
	}

	res = env.do(http.MethodPut, "/lyrics/"+env.id, "[00:01.00]手动第一句\n[00:02.00]手动第二句", map[string]string{"Content-Type": "text/plain"})
	if res.Code != http.StatusOK {
		t.Fatalf("PUT status=%d body=%s", res.Code, res.Body.String())
	}
	if err := json.Unmarshal(res.Body.Bytes(), &rec); err != nil {
		t.Fatal(err)
	}
	if rec.Source != SourceManual || !rec.Synced || len(rec.Lines) != 2 || rec.Version != 3 {
		t.Fatalf("unexpected manual record: %#v", rec)
	}

	res = env.do(http.MethodGet, "/lyrics/"+env.id+"?refresh=1", "", nil)
	if res.Code != http.StatusOK {
		t.Fatalf("manual GET status=%d", res.Code)
	}
	if err := json.Unmarshal(res.Body.Bytes(), &rec); err != nil {
		t.Fatal(err)
	}
	if rec.Source != SourceManual || env.provider.calls != 2 {
		t.Fatalf("manual must not be overwritten: %#v calls=%d", rec, env.provider.calls)
	}

	res = env.do(http.MethodDelete, "/lyrics/"+env.id, "", nil)
	if res.Code != http.StatusOK {
		t.Fatalf("DELETE status=%d body=%s", res.Code, res.Body.String())
	}

	res = env.do(http.MethodGet, "/lyrics/"+env.id, "", nil)
	if res.Code != http.StatusOK {
		t.Fatalf("GET after delete status=%d", res.Code)
	}
	if err := json.Unmarshal(res.Body.Bytes(), &rec); err != nil {
		t.Fatal(err)
	}
	if rec.Source != SourceLRCLIB || rec.Version != 1 {
		t.Fatalf("expected refetched lrclib record, got %#v", rec)
	}
}

func TestHandlerErrorsAndStats(t *testing.T) {
	env := newTestEnv(t)

	if res := env.do(http.MethodGet, "/lyrics/does-not-exist", "", nil); res.Code != http.StatusNotFound {
		t.Fatalf("unknown track status=%d", res.Code)
	}
	if res := env.do(http.MethodPut, "/lyrics/"+env.id, "   \n  ", nil); res.Code != http.StatusBadRequest {
		t.Fatalf("empty PUT status=%d body=%s", res.Code, res.Body.String())
	}
	if res := env.do(http.MethodPut, "/lyrics/"+env.id, `{"lyrics":"[00:01.00]JSON 导入"}`, map[string]string{"Content-Type": "application/json"}); res.Code != http.StatusOK {
		t.Fatalf("JSON PUT status=%d body=%s", res.Code, res.Body.String())
	}
	if res := env.do(http.MethodPost, "/lyrics/batch", `{"ids":[]}`, nil); res.Code != http.StatusOK {
		t.Fatalf("empty batch status=%d", res.Code)
	}

	res := env.do(http.MethodGet, "/lyrics/stats", "", nil)
	if res.Code != http.StatusOK {
		t.Fatalf("stats status=%d", res.Code)
	}
	var st Stats
	if err := json.Unmarshal(res.Body.Bytes(), &st); err != nil {
		t.Fatal(err)
	}
	if st.Total != 1 || st.OK != 1 || st.Manual != 1 || st.Pending != 0 || st.Done != 1 {
		t.Fatalf("unexpected stats: %#v", st)
	}
}

func TestHandlerBatch(t *testing.T) {
	env := newTestEnv(t)
	// Add a second track without a stored lyrics row.
	if err := os.WriteFile(filepath.Join(env.root, "2_李四 - 测试.mp3"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := env.lib.Scan(); err != nil {
		t.Fatal(err)
	}
	tracks := env.lib.AllTracks()
	if len(tracks) != 2 {
		t.Fatalf("expected 2 tracks, got %d", len(tracks))
	}
	// Seed one record synchronously through GET.
	if res := env.do(http.MethodGet, "/lyrics/"+env.id, "", nil); res.Code != http.StatusOK {
		t.Fatalf("seed GET status=%d", res.Code)
	}
	var otherID string
	for _, tr := range tracks {
		if tr.ID != env.id {
			otherID = tr.ID
		}
	}
	body := `{"ids":["` + env.id + `","` + otherID + `","missing"]}`
	res := env.do(http.MethodPost, "/lyrics/batch", body, nil)
	if res.Code != http.StatusOK {
		t.Fatalf("batch status=%d body=%s", res.Code, res.Body.String())
	}
	var payload struct {
		Items map[string]map[string]any `json:"items"`
	}
	if err := json.Unmarshal(res.Body.Bytes(), &payload); err != nil {
		t.Fatal(err)
	}
	if len(payload.Items) != 2 {
		t.Fatalf("unexpected batch items: %#v", payload.Items)
	}
	if payload.Items[env.id]["status"] != StatusOK {
		t.Fatalf("expected existing record, got %#v", payload.Items[env.id])
	}
	if payload.Items[otherID]["status"] != StatusPending {
		t.Fatalf("expected pending item, got %#v", payload.Items[otherID])
	}
}

func TestServiceLocalSidecarAndProviderError(t *testing.T) {
	env := newTestEnv(t)
	root := env.root
	if err := os.WriteFile(filepath.Join(root, "1_红唇 - 王峰.lrc"), []byte("[00:01.00]旁白歌词"), 0o644); err != nil {
		t.Fatal(err)
	}
	rec, err := env.service.Ensure(context.Background(), env.id, false)
	if err != nil {
		t.Fatal(err)
	}
	if rec.Source != SourceLRCFile || len(rec.Lines) != 1 || rec.Lines[0].Text != "旁白歌词" {
		t.Fatalf("unexpected sidecar record: %#v", rec)
	}
	if env.provider.calls != 0 {
		t.Fatalf("sidecar should bypass provider, calls=%d", env.provider.calls)
	}

	// Remove sidecar so the failing provider is hit.
	if err := os.Remove(filepath.Join(root, "1_红唇 - 王峰.lrc")); err != nil {
		t.Fatal(err)
	}
	if err := env.store.Delete(context.Background(), env.id); err != nil {
		t.Fatal(err)
	}
	env.provider.errs["红唇"] = errors.New("boom")
	rec, err = env.service.Ensure(context.Background(), env.id, false)
	if err != nil {
		t.Fatal(err)
	}
	if rec.Status != StatusError || !strings.Contains(rec.LastError, "boom") {
		t.Fatalf("expected error record, got %#v", rec)
	}
}
