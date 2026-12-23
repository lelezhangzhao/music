package main

import (
	"context"
	"errors"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"

	"music-agent/internal/config"
	"music-agent/internal/control"
	"music-agent/internal/library"
	"music-agent/internal/lyrics"
	"music-agent/internal/model"
	"music-agent/internal/peer"
	"music-agent/internal/stream"
	"music-agent/internal/transcode"
)

func main() {
	configPath := flag.String("config", "config.yaml", "path to config file")
	migrateOnly := flag.Bool("migrate", false, "normalize library, enrich missing metadata and exit")
	flag.Parse()

	cfg, err := config.Load(*configPath)
	if err != nil {
		log.Fatalf("load config: %v", err)
	}
	lib, err := library.Open(cfg.LibraryDir, cfg.DBPath, cfg.ExcelPath)
	if err != nil {
		log.Fatalf("open library: %v", err)
	}
	defer lib.Close()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if *migrateOnly {
		if _, err := lib.Scan(); err != nil {
			log.Fatalf("migrate scan: %v", err)
		}
		for {
			n, err := lib.EnrichMissing(ctx, 0)
			if err != nil {
				log.Fatalf("enrich: %v", err)
			}
			if n == 0 {
				break
			}
			res, err := lib.Scan()
			if err != nil {
				log.Fatalf("migrate scan: %v", err)
			}
			log.Printf("migrate scan: +%d ~%d -%d total=%d",
				len(res.Added), len(res.Updated), len(res.Removed), lib.Count())
		}
		if _, err := lib.Scan(); err != nil {
			log.Fatalf("migrate final scan: %v", err)
		}
		log.Printf("migrate done: tracks=%d", lib.Count())
		return
	}

	ctrl := control.New(cfg.ServerURL, cfg.AgentID, cfg.AgentToken)
	syncer := newSyncer(ctrl, lib)
	// 歌词拉取会改变单曲的语种/标签推导（如英文歌拿到中文歌词），
	// 单曲重算后把变化推给服务端，不依赖下一次全量 Scan。
	lib.SetTrackUpdateHook(func(t model.Track) {
		syncer.applyDelta(library.ScanResult{Updated: []model.Track{t}})
	})

	var scanMu sync.Mutex
	enrichCh := make(chan struct{}, 1)
	triggerEnrich := func() {
		select {
		case enrichCh <- struct{}{}:
		default:
		}
	}
	scan := func(label string) {
		scanMu.Lock()
		defer scanMu.Unlock()
		res, err := lib.Scan()
		if err != nil {
			log.Printf("scan (%s) failed: %v", label, err)
			return
		}
		if !res.Empty() {
			log.Printf("scan (%s): +%d ~%d -%d, total=%d version=%d",
				label, len(res.Added), len(res.Updated), len(res.Removed), lib.Count(), lib.Version())
		}
		if syncer != nil {
			syncer.applyDelta(res)
		}
		if lib.MissingMetaCount() > 0 {
			triggerEnrich()
		}
	}

	scan("initial")
	syncer.markFull()
	go syncer.run(ctx)

	lyricsService := lyrics.NewService(
		lib,
		lyrics.NewStore(lib.DB()),
		lyrics.NewLRCLIBProvider(time.Duration(cfg.LyricsFetchIntervalMs)*time.Millisecond),
	)
	go lyricsService.Run(ctx)

	// Background metadata enrichment: fills missing artists/titles for newly
	// downloaded tracks from online catalogs, then triggers a rescan.
	go func() {
		runEnrich := func() {
			for ctx.Err() == nil {
				n, err := lib.EnrichMissing(ctx, 50)
				if err != nil {
					if ctx.Err() == nil {
						log.Printf("enrich failed: %v", err)
					}
					return
				}
				if n == 0 {
					return
				}
				scan("enrich")
			}
		}
		timer := time.NewTimer(20 * time.Second)
		defer timer.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-enrichCh:
				runEnrich()
			case <-timer.C:
				if lib.MissingMetaCount() > 0 {
					runEnrich()
				}
				timer.Reset(2 * time.Minute)
			}
		}
	}()

	tc := transcode.New(lib, transcode.Config{
		Enabled:      cfg.TranscodeIsEnabled(),
		LibraryDir:   cfg.LibraryDir,
		DBPath:       cfg.DBPath,
		Dir:          cfg.TranscodeDir,
		MaxBytes:     cfg.TranscodeMaxBytes,
		Format:       cfg.TranscodeFormat,
		Bitrate:      cfg.TranscodeBitrate,
		Concurrency:  cfg.TranscodeConcurrency,
		TimeoutSec:   cfg.TranscodeTimeoutSec,
		ThresholdBps: cfg.TranscodeThresholdBps,
		FFmpegPath:   cfg.FFmpegPath,
	})
	streamHandler := stream.New(lib, tc)
	mux := http.NewServeMux()
	mux.Handle("/stream/", streamHandler)
	mux.Handle("/lyrics/", lyrics.NewHandler(lyricsService))
	mux.Handle("/transcode/", transcode.NewHandler(tc))
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	})
	localSrv := &http.Server{
		Addr:              cfg.LocalListen,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func() {
		log.Printf("local stream server listening on %s", cfg.LocalListen)
		if err := localSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Printf("local server: %v", err)
		}
	}()

	if err := lib.Watch(ctx, func() { scan("watch") }); err != nil {
		log.Printf("watch library failed: %v", err)
	}

	pm := peer.NewManager(ctrl, mux, lib.Version)
	go pm.Run(ctx)

	log.Printf("music-agent started: agent_id=%s library=%s tracks=%d", cfg.AgentID, cfg.LibraryDir, lib.Count())
	<-ctx.Done()
	log.Printf("shutting down...")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = localSrv.Shutdown(shutdownCtx)
}

// ---- catalog syncer ----

type syncWork struct {
	full    bool
	tracks  []model.Track
	removed []string
	version int64
}

type syncer struct {
	client  *control.Client
	lib     *library.Library
	trigger chan struct{}

	mu       sync.Mutex
	needFull bool
	pending  map[string]model.Track
	removed  map[string]struct{}
}

func newSyncer(client *control.Client, lib *library.Library) *syncer {
	return &syncer{
		client:  client,
		lib:     lib,
		trigger: make(chan struct{}, 1),
		pending: map[string]model.Track{},
		removed: map[string]struct{}{},
	}
}

func (s *syncer) signal() {
	select {
	case s.trigger <- struct{}{}:
	default:
	}
}

func (s *syncer) markFull() {
	s.mu.Lock()
	s.needFull = true
	s.mu.Unlock()
	s.signal()
}

func (s *syncer) applyDelta(res library.ScanResult) {
	if res.Empty() {
		return
	}
	s.mu.Lock()
	for _, t := range res.Added {
		delete(s.removed, t.ID)
		s.pending[t.ID] = t
	}
	for _, t := range res.Updated {
		delete(s.removed, t.ID)
		s.pending[t.ID] = t
	}
	for _, id := range res.Removed {
		delete(s.pending, id)
		s.removed[id] = struct{}{}
	}
	s.mu.Unlock()
	s.signal()
}

func (s *syncer) takeWork() (syncWork, bool) {
	s.mu.Lock()
	if s.needFull {
		s.needFull = false
		s.pending = map[string]model.Track{}
		s.removed = map[string]struct{}{}
		s.mu.Unlock()
		return syncWork{full: true, tracks: s.lib.AllTracks(), version: s.lib.Version()}, true
	}
	if len(s.pending) == 0 && len(s.removed) == 0 {
		s.mu.Unlock()
		return syncWork{}, false
	}
	w := syncWork{
		full:    false,
		tracks:  make([]model.Track, 0, len(s.pending)),
		removed: make([]string, 0, len(s.removed)),
		version: s.lib.Version(),
	}
	for _, t := range s.pending {
		w.tracks = append(w.tracks, t)
	}
	for id := range s.removed {
		w.removed = append(w.removed, id)
	}
	s.pending = map[string]model.Track{}
	s.removed = map[string]struct{}{}
	s.mu.Unlock()
	return w, true
}

func (s *syncer) requeue(w syncWork) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if w.full {
		s.needFull = true
		return
	}
	for _, t := range w.tracks {
		if _, ok := s.pending[t.ID]; !ok {
			s.pending[t.ID] = t
		}
	}
	for _, id := range w.removed {
		if _, ok := s.pending[id]; !ok {
			s.removed[id] = struct{}{}
		}
	}
}

func (s *syncer) run(ctx context.Context) {
	const chunk = 1000
	for {
		select {
		case <-ctx.Done():
			return
		case <-s.trigger:
		}
		for {
			w, ok := s.takeWork()
			if !ok {
				break
			}
			err := s.send(ctx, w, chunk)
			if err != nil {
				if ctx.Err() != nil {
					return
				}
				log.Printf("catalog sync failed (full=%v tracks=%d removed=%d): %v; retrying in 3s",
					w.full, len(w.tracks), len(w.removed), err)
				s.requeue(w)
				select {
				case <-ctx.Done():
					return
				case <-time.After(3 * time.Second):
				}
				s.signal()
				continue
			}
			if w.full {
				log.Printf("catalog full sync ok: tracks=%d version=%d", len(w.tracks), w.version)
			} else {
				log.Printf("catalog delta sync ok: upsert=%d removed=%d version=%d",
					len(w.tracks), len(w.removed), w.version)
			}
		}
	}
}

func (s *syncer) send(ctx context.Context, w syncWork, chunk int) error {
	if w.full {
		if len(w.tracks) == 0 {
			return s.client.Sync(ctx, w.version, true, nil, nil)
		}
		for i := 0; i < len(w.tracks); i += chunk {
			end := i + chunk
			if end > len(w.tracks) {
				end = len(w.tracks)
			}
			if err := s.client.Sync(ctx, w.version, i == 0, w.tracks[i:end], nil); err != nil {
				return err
			}
		}
		return nil
	}
	for i := 0; i < len(w.tracks); i += chunk {
		end := i + chunk
		if end > len(w.tracks) {
			end = len(w.tracks)
		}
		if err := s.client.Sync(ctx, w.version, false, w.tracks[i:end], nil); err != nil {
			return err
		}
	}
	if len(w.removed) > 0 {
		return s.client.Sync(ctx, w.version, false, nil, w.removed)
	}
	return nil
}
