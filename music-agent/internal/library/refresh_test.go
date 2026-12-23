package library

import (
	"os"
	"path/filepath"
	"testing"

	"music-agent/internal/model"
)

// TestRefreshDerivedRecomputesLangFromLyrics reproduces the "late lyrics" gap:
// Scan reuses rows whose file did not change, so a lyrics record fetched after
// the scan never updated the track language until RefreshDerived was added.
func TestRefreshDerivedRecomputesLangFromLyrics(t *testing.T) {
	root := t.TempDir()
	rel := "Letting Go - 蔡健雅.mp3"
	if err := os.WriteFile(filepath.Join(root, rel), []byte("not audio"), 0o644); err != nil {
		t.Fatal(err)
	}
	lib, err := Open(root, filepath.Join(t.TempDir(), "library.db"), "")
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer lib.Close()

	res, err := lib.Scan()
	if err != nil {
		t.Fatalf("scan: %v", err)
	}
	if len(res.Added) != 1 {
		t.Fatalf("added=%d, want 1", len(res.Added))
	}
	id := res.Added[0].ID
	before, ok := lib.Track(id)
	if !ok {
		t.Fatal("track missing after scan")
	}
	if before.Lang != LangChinese {
		t.Fatalf("pre-lyrics lang=%q, want %q", before.Lang, LangChinese)
	}

	var hooked []string
	lib.SetTrackUpdateHook(func(tr model.Track) { hooked = append(hooked, tr.ID) })

	if _, err := lib.DB().Exec(`INSERT INTO lyrics (track_id, status, source, synced, lines, version)
		VALUES (?, 'ok', 'manual', 1, ?, 1)`, id,
		`[{"time_ms":0,"text":"I'm letting go of you tonight"}]`); err != nil {
		t.Fatalf("insert lyrics: %v", err)
	}
	updated, changed := lib.RefreshDerived(id)
	if !changed {
		t.Fatal("RefreshDerived reported no change")
	}
	if updated.Lang != LangEnglish {
		t.Errorf("lang=%q, want %q", updated.Lang, LangEnglish)
	}
	track, ok := lib.Track(id)
	if !ok || track.Lang != LangEnglish {
		t.Errorf("in-memory track lang=%q ok=%v, want %q", track.Lang, ok, LangEnglish)
	}
	var dbLang, dbTags string
	if err := lib.DB().QueryRow(`SELECT lang, tags FROM tracks WHERE id = ?`, id).Scan(&dbLang, &dbTags); err != nil {
		t.Fatalf("query track: %v", err)
	}
	if dbLang != LangEnglish {
		t.Errorf("db lang=%q, want %q", dbLang, LangEnglish)
	}
	if len(hooked) != 1 || hooked[0] != id {
		t.Errorf("hook calls=%v, want [%s]", hooked, id)
	}
	if _, again := lib.RefreshDerived(id); again {
		t.Error("second RefreshDerived should be a no-op")
	}

	// A later scan keeps the refreshed row instead of reverting it.
	res, err = lib.Scan()
	if err != nil {
		t.Fatalf("rescan: %v", err)
	}
	if !res.Empty() {
		t.Fatalf("rescan should be empty, got added=%d updated=%d removed=%d", len(res.Added), len(res.Updated), len(res.Removed))
	}
	track, _ = lib.Track(id)
	if track.Lang != LangEnglish {
		t.Errorf("after rescan lang=%q, want %q", track.Lang, LangEnglish)
	}
}
