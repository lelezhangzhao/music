package transcode

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"music-agent/internal/library"
	"music-agent/internal/model"
)

func writeFakeFFmpeg(t *testing.T, sleepSec string) (string, string) {
	t.Helper()
	dir := t.TempDir()
	countFile := filepath.Join(dir, "count.txt")
	script := `#!/bin/sh
for last; do :; done
if [ -n "$FAKE_FFMPEG_COUNT" ]; then echo x >> "$FAKE_FFMPEG_COUNT"; fi
if [ -n "$FAKE_FFMPEG_SLEEP" ]; then sleep "$FAKE_FFMPEG_SLEEP"; fi
if [ "$last" = "pipe:1" ]; then
  printf 'FAKE_MP3_PAYLOAD_0123456789'
else
  printf 'FAKE_MP3_PAYLOAD_0123456789' > "$last"
fi
`
	path := filepath.Join(dir, "ffmpeg")
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("FAKE_FFMPEG_COUNT", countFile)
	t.Setenv("FAKE_FFMPEG_SLEEP", sleepSec)
	return path, countFile
}

func newTestLibrary(t *testing.T) (*library.Library, *model.Track, string) {
	t.Helper()
	libDir := t.TempDir()
	// Use distinct sizes so the two lossless tracks get different cache keys.
	files := map[string]string{
		"alpha.flac": strings.Repeat("a", 2048),
		"beta.flac":  strings.Repeat("b", 4096),
		"tiny.mp3":   "tiny",
	}
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(libDir, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	dbPath := filepath.Join(t.TempDir(), "library.db")
	lib, err := library.Open(libDir, dbPath, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := lib.Scan(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = lib.Close() })
	tracks := lib.AllTracks()
	if len(tracks) < 3 {
		t.Fatalf("scanned tracks = %d, want 3", len(tracks))
	}
	var flac *model.Track
	for i := range tracks {
		if strings.EqualFold(tracks[i].Ext, "flac") && strings.Contains(tracks[i].Title, "alpha") {
			t := tracks[i]
			flac = &t
			break
		}
	}
	if flac == nil {
		for i := range tracks {
			if strings.EqualFold(tracks[i].Ext, "flac") {
				t := tracks[i]
				flac = &t
				break
			}
		}
	}
	if flac == nil {
		t.Fatalf("no flac track found in %+v", tracks)
	}
	return lib, flac, libDir
}

func newTestService(t *testing.T, lib *library.Library, ffmpegPath string, mutate func(*Config)) *Service {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "data", "library.db")
	cfg := Config{
		Enabled:      true,
		DBPath:       dbPath,
		MaxBytes:     20 * 1024 * 1024 * 1024,
		Format:       "mp3",
		Bitrate:      128000,
		Concurrency:  2,
		TimeoutSec:   90,
		ThresholdBps: 192000,
		FFmpegPath:   ffmpegPath,
	}
	if mutate != nil {
		mutate(&cfg)
	}
	return New(lib, cfg)
}

func TestNeedsLow(t *testing.T) {
	s := &Service{thresholdBps: 192000}
	cases := []struct {
		name string
		tr   model.Track
		want bool
	}{
		{"flac", model.Track{Ext: "flac"}, true},
		{"wav", model.Track{Ext: ".WAV"}, true},
		{"ape", model.Track{Ext: "ape"}, true},
		{"aiff", model.Track{Ext: "aiff"}, true},
		{"wv", model.Track{Ext: "wv"}, true},
		{"mp3 under threshold", model.Track{Ext: "mp3", Size: 4_000_000, Duration: 240}, false},
		{"mp3 over threshold", model.Track{Ext: "mp3", Size: 12_000_000, Duration: 240}, true},
		{"mp3 unknown duration", model.Track{Ext: "mp3", Size: 12_000_000}, false},
		{"m4a over threshold", model.Track{Ext: "m4a", Size: 9_000_000, Duration: 180}, true},
	}
	for _, tc := range cases {
		if got := s.NeedsLow(&tc.tr); got != tc.want {
			t.Errorf("NeedsLow(%s) = %v, want %v", tc.name, got, tc.want)
		}
	}
	if s.NeedsLow(nil) {
		t.Error("NeedsLow(nil) = true, want false")
	}
}

func TestEnsureReadyCachedAndSingleflight(t *testing.T) {
	ffmpeg, countFile := writeFakeFFmpeg(t, "0.3")
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	if !svc.Available() {
		t.Fatal("service should be available with fake ffmpeg")
	}

	// Concurrent waiters share a single transcode run.
	var wg sync.WaitGroup
	results := make([]Result, 4)
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			res, _ := svc.Ensure(context.Background(), track.ID, "low", true)
			results[i] = res
		}(i)
	}
	wg.Wait()
	for i, res := range results {
		if res.State != StateReady {
			t.Fatalf("result[%d].State = %q, want ready (err=%v)", i, res.State, res.Err)
		}
		if res.ContentType != "audio/mpeg" || res.Ext != "mp3" || res.BitrateKbps != 128 {
			t.Fatalf("result[%d] profile fields = %+v", i, res)
		}
		if res.Size <= 0 || res.Path == "" {
			t.Fatalf("result[%d] missing path/size: %+v", i, res)
		}
	}
	raw, err := os.ReadFile(countFile)
	if err != nil {
		t.Fatal(err)
	}
	if n := len(strings.Fields(string(raw))); n != 1 {
		t.Fatalf("ffmpeg invoked %d times, want 1", n)
	}

	// Second call hits the cache.
	res, err := svc.Ensure(context.Background(), track.ID, "low", true)
	if err != nil {
		t.Fatalf("cached Ensure error: %v", err)
	}
	if res.State != StateReady || !res.Cached {
		t.Fatalf("cached Ensure = %+v, want ready+cached", res)
	}
	status := svc.Status()
	if status.CachedCount != 1 || status.CachedBytes != res.Size || status.Inflight != 0 {
		t.Fatalf("status = %+v", status)
	}
	if !status.Enabled || !status.Available || len(status.Profiles) != 1 || status.Profiles[0].Name != "low" {
		t.Fatalf("status profile fields = %+v", status)
	}
}

func TestEnsureNotNeeded(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0")
	lib, _, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	var mp3 *model.Track
	for _, tr := range lib.AllTracks() {
		if strings.EqualFold(tr.Ext, "mp3") {
			copy := tr
			mp3 = &copy
			break
		}
	}
	if mp3 == nil {
		t.Fatal("mp3 track not found")
	}
	res, err := svc.Ensure(context.Background(), mp3.ID, "low", true)
	if err != nil {
		t.Fatalf("Ensure error: %v", err)
	}
	if res.State != StateNotNeeded {
		t.Fatalf("State = %q, want not_needed", res.State)
	}
}

func TestEnsureUnsupportedWithoutFFmpeg(t *testing.T) {
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, filepath.Join(t.TempDir(), "no-such-ffmpeg"), nil)
	if svc.Available() {
		t.Fatal("service should not be available")
	}
	res, _ := svc.Ensure(context.Background(), track.ID, "low", true)
	if res.State != StateUnsupported {
		t.Fatalf("State = %q, want unsupported", res.State)
	}
	status := svc.Status()
	if status.Available || !status.Enabled {
		t.Fatalf("status = %+v, want enabled+unavailable", status)
	}
}

func TestDisabledService(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0")
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, func(c *Config) { c.Enabled = false })
	if svc.Available() {
		t.Fatal("disabled service should not be available")
	}
	res, _ := svc.Ensure(context.Background(), track.ID, "low", true)
	if res.State != StateUnsupported {
		t.Fatalf("State = %q, want unsupported", res.State)
	}
}

func TestDirInsideLibraryIsCorrected(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0")
	lib, _, libDir := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, func(c *Config) {
		c.LibraryDir = libDir
		c.Dir = filepath.Join(libDir, "transcode")
	})
	if isWithinDir(svc.Dir(), libDir) {
		t.Fatalf("transcode dir %q should not be inside library dir %q", svc.Dir(), libDir)
	}
}

func TestFailingFFmpegReturnsFailed(t *testing.T) {
	dir := t.TempDir()
	ffmpeg := filepath.Join(dir, "ffmpeg")
	script := "#!/bin/sh\necho 'boom: invalid data' >&2\nexit 1\n"
	if err := os.WriteFile(ffmpeg, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	res, err := svc.Ensure(context.Background(), track.ID, "low", true)
	if res.State != StateFailed || err == nil {
		t.Fatalf("Ensure = (%+v, %v), want failed with error", res, err)
	}
	if !strings.Contains(res.Err.Error(), "boom") {
		t.Fatalf("error = %v, want ffmpeg stderr included", res.Err)
	}
	// Failed state must not leave an inflight entry behind.
	if st := svc.Status(); st.Inflight != 0 {
		t.Fatalf("inflight after failure = %d, want 0", st.Inflight)
	}
}

func TestWaitFalsePendingAndLaterReady(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0.4")
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	res, _ := svc.Ensure(context.Background(), track.ID, "low", false)
	if res.State != StatePending {
		t.Fatalf("State = %q, want pending", res.State)
	}
	// Now wait for completion.
	res, _ = svc.Ensure(context.Background(), track.ID, "low", true)
	if res.State != StateReady {
		t.Fatalf("State = %q, want ready, err=%v", res.State, res.Err)
	}
}

func TestLRUEvictsOldest(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0")
	lib, _, _ := newTestLibrary(t)
	// Fake output is 28 bytes; allow only one file to fit.
	svc := newTestService(t, lib, ffmpeg, func(c *Config) { c.MaxBytes = 30 })
	var flacs []model.Track
	for _, tr := range lib.AllTracks() {
		if strings.EqualFold(tr.Ext, "flac") {
			flacs = append(flacs, tr)
		}
	}
	if len(flacs) < 2 {
		t.Fatalf("need 2 flac tracks, got %d", len(flacs))
	}
	first, _ := svc.Ensure(context.Background(), flacs[0].ID, "low", true)
	if first.State != StateReady {
		t.Fatalf("first State = %q", first.State)
	}
	time.Sleep(20 * time.Millisecond)
	second, _ := svc.Ensure(context.Background(), flacs[1].ID, "low", true)
	if second.State != StateReady {
		t.Fatalf("second State = %q", second.State)
	}
	if _, err := os.Stat(first.Path); !os.IsNotExist(err) {
		t.Fatalf("oldest variant %q should have been evicted", first.Path)
	}
	if _, err := os.Stat(second.Path); err != nil {
		t.Fatalf("newest variant missing: %v", err)
	}
}

func TestMtimeChangeInvalidatesKey(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0")
	lib, track, libDir := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	res, _ := svc.Ensure(context.Background(), track.ID, "low", true)
	if res.State != StateReady {
		t.Fatalf("State = %q", res.State)
	}
	src := filepath.Join(libDir, track.Title)
	if _, err := os.Stat(src); err != nil {
		// Title may be parsed differently; find the flac file by walking.
		entries, _ := os.ReadDir(libDir)
		for _, e := range entries {
			if strings.HasSuffix(e.Name(), ".flac") && strings.Contains(e.Name(), "alpha") {
				src = filepath.Join(libDir, e.Name())
			}
		}
	}
	future := time.Now().Add(10 * time.Second)
	if err := os.Chtimes(src, future, future); err != nil {
		t.Fatal(err)
	}
	if _, err := lib.Scan(); err != nil {
		t.Fatal(err)
	}
	updated, ok := lib.Track(track.ID)
	if !ok {
		t.Fatal("track disappeared after rescan")
	}
	if updated.Mtime == track.Mtime {
		t.Fatalf("mtime did not change: %d", updated.Mtime)
	}
	res2, _ := svc.Ensure(context.Background(), track.ID, "low", true)
	if res2.State != StateReady || res2.Cached {
		t.Fatalf("after mtime change = %+v, want newly transcoded", res2)
	}
	if res2.Path == res.Path {
		t.Fatalf("expected new cache path after mtime change, both %q", res.Path)
	}
}

func TestUnknownProfile(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0")
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	res, err := svc.Ensure(context.Background(), track.ID, "bogus", true)
	if err == nil || res.State != StateFailed {
		t.Fatalf("Ensure bogus = (%+v, %v), want failed", res, err)
	}
}

func TestOpenLowStreamPersistsCache(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0")
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	if _, ok := svc.LookupLow(track); ok {
		t.Fatal("low variant should not be cached yet")
	}
	_, absPath, err := lib.Open(track.ID)
	if err != nil {
		t.Fatal(err)
	}
	stream, err := svc.OpenLowStream(context.Background(), track, absPath)
	if err != nil {
		t.Fatalf("OpenLowStream: %v", err)
	}
	data, err := io.ReadAll(stream)
	if err != nil {
		t.Fatalf("read stream: %v", err)
	}
	_ = stream.Close()
	if string(data) != "FAKE_MP3_PAYLOAD_0123456789" {
		t.Fatalf("streamed = %q", data)
	}
	res, ok := svc.LookupLow(track)
	if !ok {
		t.Fatal("low variant should be cached after stream completes")
	}
	st, err := os.Stat(res.Path)
	if err != nil || st.Size() != int64(len(data)) {
		t.Fatalf("cached file stat = (%v, %v), want size %d", st, err, len(data))
	}
}

func TestEnsureWaitsForStreamingTranscode(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0.3")
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	_, absPath, err := lib.Open(track.ID)
	if err != nil {
		t.Fatal(err)
	}
	stream, err := svc.OpenLowStream(context.Background(), track, absPath)
	if err != nil {
		t.Fatalf("OpenLowStream: %v", err)
	}
	done := make(chan Result, 1)
	go func() {
		res, _ := svc.Ensure(context.Background(), track.ID, ProfileLow, true)
		done <- res
	}()
	time.Sleep(50 * time.Millisecond)
	if _, err := io.ReadAll(stream); err != nil {
		t.Fatalf("read stream: %v", err)
	}
	_ = stream.Close()
	res := <-done
	if res.State != StateReady || res.Path == "" {
		t.Fatalf("Ensure joined streaming = %+v, want ready with cache path", res)
	}
}

func TestOpenLowStreamCancelDiscardsCache(t *testing.T) {
	ffmpeg, _ := writeFakeFFmpeg(t, "0.2")
	lib, track, _ := newTestLibrary(t)
	svc := newTestService(t, lib, ffmpeg, nil)
	_, absPath, err := lib.Open(track.ID)
	if err != nil {
		t.Fatal(err)
	}
	stream, err := svc.OpenLowStream(context.Background(), track, absPath)
	if err != nil {
		t.Fatalf("OpenLowStream: %v", err)
	}
	_ = stream.Close()
	if _, ok := svc.LookupLow(track); ok {
		t.Fatal("cancelled stream must not leave a cached low variant")
	}
	entries, _ := os.ReadDir(svc.Dir())
	for _, e := range entries {
		if strings.HasSuffix(e.Name(), ".tmp") {
			t.Fatalf("leftover temp file %q", e.Name())
		}
	}
}
