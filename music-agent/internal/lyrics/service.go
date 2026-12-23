package lyrics

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/dhowden/tag"

	"music-agent/internal/library"
	"music-agent/internal/model"
)

var (
	// ErrTrackNotFound means the track id is not part of the library.
	ErrTrackNotFound = errors.New("track not found")
	// ErrEmptyLyrics means manual import content parsed to zero lines.
	ErrEmptyLyrics = errors.New("empty lyrics")
)

const (
	notFoundTTL   = 7 * 24 * time.Hour
	errorRetryTTL = 10 * time.Minute
)

type fetchCall struct {
	done chan struct{}
	rec  *Record
	err  error
}

// Service owns the agent's unified lyrics pipeline: local sources first, then
// the external provider, all persisted in SQLite with single-flight fetching.
type Service struct {
	lib      *library.Library
	store    *Store
	provider Provider

	mu       sync.Mutex
	inflight map[string]*fetchCall
	wake     chan struct{}
}

func NewService(lib *library.Library, store *Store, provider Provider) *Service {
	return &Service{
		lib:      lib,
		store:    store,
		provider: provider,
		inflight: make(map[string]*fetchCall),
		wake:     make(chan struct{}, 1),
	}
}

func (s *Service) Store() *Store { return s.store }

// refreshDerived 在歌词变化后重算该曲的语种/标签（仅当与旧值不同时落库）。
func (s *Service) refreshDerived(trackID string) {
	if s.lib != nil {
		s.lib.RefreshDerived(trackID)
	}
}

// Wake nudges the background filler (e.g. after a manual override was removed).
func (s *Service) Wake() {
	select {
	case s.wake <- struct{}{}:
	default:
	}
}

// Ensure returns a stored record, fetching synchronously when the row is
// missing, failed, stale or refresh was requested. Manual overrides always win
// unless they are deleted first.
func (s *Service) Ensure(ctx context.Context, trackID string, refresh bool) (*Record, error) {
	track, ok := s.lib.Track(trackID)
	if !ok {
		return nil, ErrTrackNotFound
	}
	existing, err := s.store.Get(ctx, trackID)
	if err != nil {
		return nil, err
	}
	if existing != nil {
		if existing.Source == SourceManual {
			return existing, nil
		}
		if !refresh && !isStale(existing, time.Now().UnixMilli()) {
			return existing, nil
		}
	}
	return s.fetchTrack(ctx, *track, refresh)
}

// Lookup returns an existing record without blocking. Missing rows trigger an
// asynchronous high-priority fetch so batch prefetch warms upcoming tracks.
func (s *Service) Lookup(ctx context.Context, trackID string) (*Record, bool, error) {
	track, ok := s.lib.Track(trackID)
	if !ok {
		return nil, false, nil
	}
	rec, err := s.store.Get(ctx, trackID)
	if err != nil {
		return nil, true, err
	}
	if rec == nil || isStale(rec, time.Now().UnixMilli()) {
		if rec == nil || rec.Source != SourceManual {
			go func(t model.Track) {
				fctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
				defer cancel()
				_, _ = s.fetchTrack(fctx, t, false)
			}(*track)
		}
	}
	return rec, true, nil
}

func isStale(rec *Record, nowMs int64) bool {
	if rec == nil {
		return true
	}
	switch rec.Status {
	case StatusOK, StatusInstrumental:
		return false
	case StatusNotFound:
		return nowMs-rec.CheckedAt >= notFoundTTL.Milliseconds()
	case StatusError:
		return nowMs-rec.CheckedAt >= errorRetryTTL.Milliseconds()
	default:
		return true
	}
}

func (s *Service) fetchTrack(ctx context.Context, track model.Track, refresh bool) (*Record, error) {
	s.mu.Lock()
	if call, ok := s.inflight[track.ID]; ok {
		s.mu.Unlock()
		select {
		case <-call.done:
			return call.rec, call.err
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	call := &fetchCall{done: make(chan struct{})}
	s.inflight[track.ID] = call
	s.mu.Unlock()

	var (
		rec *Record
		err error
	)
	// 无论正常返回还是 panic 都必须通知等待者并清理 inflight，
	// 否则该曲目后续请求会永久阻塞在 <-call.done。
	defer func() {
		if r := recover(); r != nil {
			call.rec = nil
			call.err = fmt.Errorf("lyrics: fetch panic: %v", r)
			close(call.done)
			s.mu.Lock()
			delete(s.inflight, track.ID)
			s.mu.Unlock()
			panic(r)
		}
		call.rec, call.err = rec, err
		close(call.done)
		s.mu.Lock()
		delete(s.inflight, track.ID)
		s.mu.Unlock()
	}()
	rec, err = s.doFetch(ctx, track, refresh)
	return rec, err
}

func (s *Service) doFetch(ctx context.Context, track model.Track, refresh bool) (*Record, error) {
	existing, err := s.store.Get(ctx, track.ID)
	if err != nil {
		return nil, err
	}
	if existing != nil && existing.Source == SourceManual {
		return existing, nil
	}

	if local := s.fetchLocal(track); local != nil {
		saved, err := s.store.Put(ctx, local)
		if err != nil {
			return nil, err
		}
		s.refreshDerived(track.ID)
		log.Printf("lyrics: local source=%s track=%s synced=%v lines=%d",
			saved.Source, track.ID, saved.Synced, len(saved.Lines))
		return saved, nil
	}

	result, err := s.provider.Fetch(ctx, track)
	now := time.Now().UnixMilli()
	if err != nil {
		if existing != nil {
			log.Printf("lyrics: fetch failed track=%s: %v (keep previous status=%s)",
				track.ID, err, existing.Status)
			return existing, nil
		}
		failed := &Record{
			TrackID:   track.ID,
			Status:    StatusError,
			Source:    SourceLRCLIB,
			UpdatedAt: now,
			CheckedAt: now,
			LastError: err.Error(),
		}
		saved, saveErr := s.store.Put(ctx, failed)
		if saveErr != nil {
			return nil, saveErr
		}
		s.refreshDerived(track.ID)
		log.Printf("lyrics: fetch error track=%s: %v", track.ID, err)
		return saved, nil
	}

	rec := &Record{
		TrackID:       track.ID,
		Source:        SourceLRCLIB,
		MatchedTitle:  result.MatchedTitle,
		MatchedArtist: result.MatchedArtist,
		UpdatedAt:     now,
		CheckedAt:     now,
	}
	switch result.Status {
	case StatusOK:
		if len(result.Lines) == 0 {
			rec.Status = StatusNotFound
		} else {
			rec.Status = StatusOK
			rec.Synced = result.Synced
			rec.Lines = result.Lines
		}
	case StatusInstrumental, StatusNotFound:
		rec.Status = result.Status
	default:
		rec.Status = StatusNotFound
	}
	saved, err := s.store.Put(ctx, rec)
	if err != nil {
		return nil, err
	}
	s.refreshDerived(track.ID)
	if refresh {
		log.Printf("lyrics: refresh track=%q/%q -> status=%s synced=%v lines=%d",
			track.Title, track.Artist, saved.Status, saved.Synced, len(saved.Lines))
	}
	return saved, nil
}

// fetchLocal reads a same-name .lrc sidecar first, then embedded lyrics tags.
func (s *Service) fetchLocal(track model.Track) *Record {
	_, abs, err := s.lib.Open(track.ID)
	if err != nil {
		return nil
	}
	base := strings.TrimSuffix(abs, filepath.Ext(abs))
	for _, ext := range []string{".lrc", ".LRC", ".Lrc"} {
		data, err := os.ReadFile(base + ext)
		if err != nil {
			continue
		}
		raw := strings.TrimSpace(string(data))
		if raw == "" {
			continue
		}
		synced, lines := Parse(raw)
		if len(lines) == 0 {
			continue
		}
		now := time.Now().UnixMilli()
		return &Record{
			TrackID:   track.ID,
			Status:    StatusOK,
			Source:    SourceLRCFile,
			Synced:    synced,
			Lines:     lines,
			UpdatedAt: now,
			CheckedAt: now,
		}
	}
	if raw := strings.TrimSpace(readEmbeddedLyrics(abs)); raw != "" {
		synced, lines := Parse(raw)
		if len(lines) > 0 {
			now := time.Now().UnixMilli()
			return &Record{
				TrackID:   track.ID,
				Status:    StatusOK,
				Source:    SourceEmbedded,
				Synced:    synced,
				Lines:     lines,
				UpdatedAt: now,
				CheckedAt: now,
			}
		}
	}
	return nil
}

func readEmbeddedLyrics(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	meta, err := tag.ReadFrom(f)
	if err != nil {
		return ""
	}
	return meta.Lyrics()
}

// PutManual stores user-provided LRC or plain text, overriding automatic
// sources until deleted.
func (s *Service) PutManual(ctx context.Context, trackID, raw string) (*Record, error) {
	if _, ok := s.lib.Track(trackID); !ok {
		return nil, ErrTrackNotFound
	}
	synced, lines := Parse(raw)
	if len(lines) == 0 {
		return nil, ErrEmptyLyrics
	}
	now := time.Now().UnixMilli()
	rec := &Record{
		TrackID:   trackID,
		Status:    StatusOK,
		Source:    SourceManual,
		Synced:    synced,
		Lines:     lines,
		UpdatedAt: now,
		CheckedAt: now,
	}
	saved, err := s.store.Put(ctx, rec)
	if err != nil {
		return nil, err
	}
	s.refreshDerived(trackID)
	log.Printf("lyrics: manual import track=%s synced=%v lines=%d version=%d",
		trackID, saved.Synced, len(saved.Lines), saved.Version)
	return saved, nil
}

// DeleteOverride removes the stored row (including manual imports) and wakes
// the background filler to refetch it automatically.
func (s *Service) DeleteOverride(ctx context.Context, trackID string) error {
	if _, ok := s.lib.Track(trackID); !ok {
		return ErrTrackNotFound
	}
	if err := s.store.Delete(ctx, trackID); err != nil {
		return err
	}
	s.refreshDerived(trackID)
	log.Printf("lyrics: cleared track=%s, scheduled refetch", trackID)
	s.Wake()
	return nil
}

// Stats reports lyrics coverage for the whole library.
func (s *Service) Stats(ctx context.Context) (Stats, error) {
	counts, manual, err := s.store.Counts(ctx)
	if err != nil {
		return Stats{}, err
	}
	st := Stats{Total: s.lib.Count(), Manual: manual}
	st.OK = counts[StatusOK]
	st.Instrumental = counts[StatusInstrumental]
	st.NotFound = counts[StatusNotFound]
	st.Error = counts[StatusError]
	known := 0
	for _, n := range counts {
		known += n
	}
	st.Pending = st.Total - known
	if st.Pending < 0 {
		st.Pending = 0
	}
	st.Done = st.OK + st.Instrumental + st.NotFound
	return st, nil
}

// Run is the rate-limited full-library background filler. It refuses to run
// concurrently with itself and exits when ctx is canceled.
func (s *Service) Run(ctx context.Context) {
	log.Printf("lyrics: background filler started")
	if !sleepCtx(ctx, 3*time.Second) {
		return
	}
	for {
		if ctx.Err() != nil {
			return
		}
		pending, err := s.pendingTracks(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			log.Printf("lyrics: scan pending failed: %v", err)
			if !sleepCtx(ctx, 10*time.Second) {
				return
			}
			continue
		}
		if len(pending) == 0 {
			select {
			case <-ctx.Done():
				return
			case <-s.wake:
			case <-time.After(15 * time.Minute):
			}
			continue
		}
		log.Printf("lyrics: background pass pending=%d", len(pending))
		processed := 0
		for _, track := range pending {
			if ctx.Err() != nil {
				return
			}
			fctx, cancel := context.WithTimeout(ctx, 30*time.Second)
			rec, err := s.fetchTrack(fctx, track, false)
			cancel()
			processed++
			if err != nil {
				if ctx.Err() != nil {
					return
				}
				log.Printf("lyrics: background fetch track=%s failed: %v", track.ID, err)
				if !sleepCtx(ctx, 2*time.Second) {
					return
				}
				continue
			}
			if rec != nil {
				if rec.Status == StatusError {
					delay := 2 * time.Second
					if strings.Contains(rec.LastError, ErrRateLimited.Error()) {
						delay = 30 * time.Second
					}
					if !sleepCtx(ctx, delay) {
						return
					}
				}
			}
			if processed%25 == 0 {
				if st, statErr := s.Stats(context.Background()); statErr == nil {
					log.Printf("lyrics: background progress processed=%d/%d ok=%d instrumental=%d not_found=%d error=%d pending=%d",
						processed, len(pending), st.OK, st.Instrumental, st.NotFound, st.Error, st.Pending)
				}
			}
		}
		if st, statErr := s.Stats(context.Background()); statErr == nil {
			log.Printf("lyrics: background pass done processed=%d ok=%d instrumental=%d not_found=%d error=%d pending=%d",
				processed, st.OK, st.Instrumental, st.NotFound, st.Error, st.Pending)
		}
	}
}

func (s *Service) pendingTracks(ctx context.Context) ([]model.Track, error) {
	states, err := s.store.States(ctx)
	if err != nil {
		return nil, err
	}
	now := time.Now().UnixMilli()
	tracks := s.lib.AllTracks()
	pending := make([]model.Track, 0)
	for _, t := range tracks {
		st, ok := states[t.ID]
		if !ok || st.Status == "" || st.Status == StatusPending {
			pending = append(pending, t)
			continue
		}
		switch st.Status {
		case StatusOK, StatusInstrumental:
			// done
		case StatusNotFound:
			if now-st.CheckedAt >= notFoundTTL.Milliseconds() {
				pending = append(pending, t)
			}
		case StatusError:
			if now-st.CheckedAt >= errorRetryTTL.Milliseconds() {
				pending = append(pending, t)
			}
		default:
			pending = append(pending, t)
		}
	}
	return pending, nil
}

func sleepCtx(ctx context.Context, d time.Duration) bool {
	if d <= 0 {
		return ctx.Err() == nil
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}
