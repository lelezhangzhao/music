package transcode

import (
	"context"
	"crypto/sha1"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"music-agent/internal/library"
	"music-agent/internal/model"
)

const (
	StateReady       = "ready"
	StatePending     = "pending"
	StateNotNeeded   = "not_needed"
	StateUnsupported = "unsupported"
	StateFailed      = "failed"

	// ProfileLow is the only profile supported in P0: CBR 128k MP3 (or AAC).
	ProfileLow = "low"
)

type Config struct {
	Enabled      bool
	LibraryDir   string
	DBPath       string
	Dir          string
	MaxBytes     int64
	Format       string
	Bitrate      int
	Concurrency  int
	TimeoutSec   int
	ThresholdBps int
	FFmpegPath   string
}

type Profile struct {
	Name        string `json:"name"`
	Ext         string `json:"ext"`
	ContentType string `json:"content_type"`
	BitrateKbps int    `json:"bitrate_kbps"`
}

type Result struct {
	State       string // ready | pending | not_needed | unsupported | failed
	Profile     string
	Path        string
	Size        int64
	Ext         string
	ContentType string
	BitrateKbps int
	Cached      bool
	Err         error
}

type Status struct {
	Enabled     bool      `json:"enabled"`
	Available   bool      `json:"available"`
	Profiles    []Profile `json:"profiles"`
	CachedBytes int64     `json:"cached_bytes"`
	CachedCount int       `json:"cached_count"`
	MaxBytes    int64     `json:"max_bytes"`
	Inflight    int       `json:"inflight"`
}

type call struct {
	done chan struct{}
	res  Result
}

type Service struct {
	lib *library.Library

	enabled      bool
	dir          string
	maxBytes     int64
	format       string
	bitrate      int
	thresholdBps int
	timeout      time.Duration
	ffmpegPath   string
	ffmpegOK     bool
	sem          chan struct{}

	mu       sync.Mutex
	inflight map[string]*call

	evictMu sync.Mutex
}

// New constructs the transcode service. When ffmpeg is unavailable the service
// degrades gracefully: Available() reports false and Ensure returns unsupported.
func New(lib *library.Library, cfg Config) *Service {
	format := strings.ToLower(strings.TrimSpace(cfg.Format))
	if format == "" {
		format = "mp3"
	}
	if format != "mp3" && format != "aac" {
		log.Printf("transcode: unsupported format %q, falling back to mp3", format)
		format = "mp3"
	}
	bitrate := cfg.Bitrate
	if bitrate <= 0 {
		bitrate = 128000
	}
	concurrency := cfg.Concurrency
	if concurrency <= 0 {
		concurrency = 2
	}
	timeoutSec := cfg.TimeoutSec
	if timeoutSec <= 0 {
		timeoutSec = 90
	}
	threshold := cfg.ThresholdBps
	if threshold <= 0 {
		threshold = 192000
	}
	maxBytes := cfg.MaxBytes
	if maxBytes <= 0 {
		maxBytes = 20 * 1024 * 1024 * 1024
	}
	dir := strings.TrimSpace(cfg.Dir)
	if dir == "" {
		dir = defaultDir(cfg)
	}
	if cfg.LibraryDir != "" && isWithinDir(dir, cfg.LibraryDir) {
		def := defaultDir(cfg)
		log.Printf("transcode: dir %q is inside library_dir %q, forcing default %q", dir, cfg.LibraryDir, def)
		dir = def
	}
	if abs, err := filepath.Abs(dir); err == nil {
		dir = abs
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		log.Printf("transcode: create cache dir %q failed: %v", dir, err)
	}

	s := &Service{
		lib:          lib,
		enabled:      cfg.Enabled,
		dir:          dir,
		maxBytes:     maxBytes,
		format:       format,
		bitrate:      bitrate,
		thresholdBps: threshold,
		timeout:      time.Duration(timeoutSec) * time.Second,
		ffmpegPath:   resolveFFmpeg(cfg.FFmpegPath),
		sem:          make(chan struct{}, concurrency),
		inflight:     map[string]*call{},
	}
	s.ffmpegOK = s.ffmpegPath != ""
	if !s.enabled {
		log.Printf("transcode: disabled by config")
	} else if !s.ffmpegOK {
		log.Printf("transcode: ffmpeg not found (ffmpeg_path=%q); low-bitrate variants disabled", cfg.FFmpegPath)
	} else {
		log.Printf("transcode: available ffmpeg=%s dir=%s format=%s bitrate=%d max_bytes=%d",
			s.ffmpegPath, s.dir, s.format, s.bitrate, s.maxBytes)
	}
	return s
}

func defaultDir(cfg Config) string {
	if cfg.DBPath != "" {
		return filepath.Join(filepath.Dir(cfg.DBPath), "transcode")
	}
	return filepath.Join("data", "transcode")
}

func isWithinDir(dir, root string) bool {
	absDir, err1 := filepath.Abs(dir)
	absRoot, err2 := filepath.Abs(root)
	if err1 != nil || err2 != nil {
		return false
	}
	rel, err := filepath.Rel(absRoot, absDir)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator)))
}

func resolveFFmpeg(configured string) string {
	configured = strings.TrimSpace(configured)
	if configured != "" {
		// Explicit path: do not fall back to PATH when invalid so that
		// operators can force the graceful degradation path.
		if p, err := exec.LookPath(configured); err == nil {
			return p
		}
		return ""
	}
	if p, err := exec.LookPath("ffmpeg"); err == nil {
		return p
	}
	return ""
}

func (s *Service) Enabled() bool { return s != nil && s.enabled }

func (s *Service) Available() bool { return s != nil && s.enabled && s.ffmpegOK }

func (s *Service) Dir() string {
	if s == nil {
		return ""
	}
	return s.dir
}

// NeedsLow reports whether a track is high-bitrate enough that a low variant
// is worthwhile. Lossless containers always qualify; lossy formats qualify only
// when their average bitrate exceeds the configured threshold.
func (s *Service) NeedsLow(t *model.Track) bool {
	if t == nil {
		return false
	}
	threshold := 192000
	if s != nil && s.thresholdBps > 0 {
		threshold = s.thresholdBps
	}
	ext := strings.ToLower(strings.TrimPrefix(t.Ext, "."))
	switch ext {
	case "flac", "wav", "ape", "aiff", "wv":
		return true
	}
	if t.Duration > 0 && t.Size > 0 {
		return float64(t.Size)*8/t.Duration > float64(threshold)
	}
	return false
}

func (s *Service) profile() Profile {
	ext := "mp3"
	ctype := "audio/mpeg"
	if s.format == "aac" {
		ext = "aac"
		ctype = "audio/aac"
	}
	return Profile{Name: ProfileLow, Ext: ext, ContentType: ctype, BitrateKbps: s.bitrate / 1000}
}

func (s *Service) baseResult(state string) Result {
	var prof Profile
	if s != nil {
		prof = s.profile()
	} else {
		prof = Profile{Name: ProfileLow, Ext: "mp3", ContentType: "audio/mpeg", BitrateKbps: 128}
	}
	return Result{
		State:       state,
		Profile:     prof.Name,
		Ext:         prof.Ext,
		ContentType: prof.ContentType,
		BitrateKbps: prof.BitrateKbps,
	}
}

func (s *Service) cachePath(track *model.Track, prof Profile) string {
	sum := sha1.Sum([]byte(track.ID))
	key := hex.EncodeToString(sum[:])[:16]
	name := fmt.Sprintf("%s-%d-%d-%s.%s", key, track.Mtime, track.Size, prof.Name, prof.Ext)
	return filepath.Join(s.dir, name)
}

// Ensure makes sure a low variant exists for trackID. wait=false returns
// immediately with pending while transcoding continues in the background.
func (s *Service) Ensure(ctx context.Context, trackID, profile string, wait bool) (Result, error) {
	if s == nil || !s.enabled {
		return (&Service{}).baseResult(StateUnsupported), nil
	}
	profile = strings.TrimSpace(profile)
	if profile == "" {
		profile = ProfileLow
	}
	prof := s.profile()
	if profile != prof.Name {
		err := fmt.Errorf("unknown profile %q", profile)
		r := s.baseResult(StateFailed)
		r.Profile = profile
		r.Err = err
		return r, err
	}
	track, absPath, err := s.lib.Open(trackID)
	if err != nil {
		r := s.baseResult(StateFailed)
		r.Err = err
		return r, err
	}
	if !s.NeedsLow(track) {
		return s.baseResult(StateNotNeeded), nil
	}

	dst := s.cachePath(track, prof)
	if st, statErr := os.Stat(dst); statErr == nil && st.Size() > 0 {
		now := time.Now()
		_ = os.Chtimes(dst, now, now)
		r := s.baseResult(StateReady)
		r.Path = dst
		r.Size = st.Size()
		r.Cached = true
		return r, nil
	}
	if !s.ffmpegOK {
		return s.baseResult(StateUnsupported), nil
	}

	s.mu.Lock()
	if existing, ok := s.inflight[dst]; ok {
		s.mu.Unlock()
		if !wait {
			return s.baseResult(StatePending), nil
		}
		select {
		case <-existing.done:
			return existing.res, existing.res.Err
		case <-ctx.Done():
			return s.baseResult(StatePending), nil
		}
	}
	c := &call{done: make(chan struct{})}
	s.inflight[dst] = c
	s.mu.Unlock()

	go s.runTranscode(track, absPath, prof, dst, c)

	if !wait {
		return s.baseResult(StatePending), nil
	}
	select {
	case <-c.done:
		return c.res, c.res.Err
	case <-ctx.Done():
		return s.baseResult(StatePending), nil
	}
}

func (s *Service) runTranscode(track *model.Track, srcPath string, prof Profile, dst string, c *call) {
	res := s.baseResult(StateFailed)
	defer func() {
		s.mu.Lock()
		if s.inflight[dst] == c {
			delete(s.inflight, dst)
		}
		s.mu.Unlock()
		c.res = res
		close(c.done)
	}()

	select {
	case s.sem <- struct{}{}:
	case <-time.After(s.timeout):
		res.Err = errors.New("transcode queue timeout")
		return
	}
	defer func() { <-s.sem }()

	if st, err := os.Stat(dst); err == nil && st.Size() > 0 {
		res.State = StateReady
		res.Path = dst
		res.Size = st.Size()
		res.Cached = true
		return
	}

	tctx, cancel := context.WithTimeout(context.Background(), s.timeout)
	defer cancel()
	tmp := dst + ".tmp"
	cmd := exec.CommandContext(tctx, s.ffmpegPath, s.ffmpegArgs(srcPath, tmp, prof)...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		_ = os.Remove(tmp)
		msg := strings.TrimSpace(string(out))
		if len(msg) > 300 {
			msg = msg[:300]
		}
		if errors.Is(tctx.Err(), context.DeadlineExceeded) {
			err = fmt.Errorf("ffmpeg timeout after %s", s.timeout)
		} else if msg != "" {
			err = fmt.Errorf("ffmpeg: %v: %s", err, msg)
		}
		res.Err = err
		return
	}
	st, statErr := os.Stat(tmp)
	if statErr != nil || st.Size() == 0 {
		_ = os.Remove(tmp)
		res.Err = errors.New("ffmpeg produced empty output")
		return
	}
	if err := os.Rename(tmp, dst); err != nil {
		_ = os.Remove(tmp)
		res.Err = err
		return
	}
	now := time.Now()
	_ = os.Chtimes(dst, now, now)
	s.evict(dst)
	res.State = StateReady
	res.Path = dst
	res.Size = st.Size()
	res.Cached = false
}

func (s *Service) ffmpegArgs(src, tmp string, _ Profile) []string {
	bitrate := fmt.Sprintf("%dk", s.bitrate/1000)
	args := []string{
		"-hide_banner", "-loglevel", "error", "-nostdin", "-y",
		"-i", src,
		"-vn", "-map_metadata", "-1",
	}
	if s.format == "aac" {
		args = append(args, "-c:a", "aac", "-b:a", bitrate, "-ar", "44100", "-ac", "2", "-f", "adts", tmp)
	} else {
		args = append(args, "-c:a", "libmp3lame", "-b:a", bitrate, "-ar", "44100", "-ac", "2", "-f", "mp3", tmp)
	}
	return args
}

// LowProfile returns the metadata of the low-bitrate variant produced by this service.
func (s *Service) LowProfile() Profile {
	if s == nil {
		return Profile{Name: ProfileLow, Ext: "mp3", ContentType: "audio/mpeg", BitrateKbps: 128}
	}
	return s.profile()
}

// LookupLow reports whether the low variant of track is already cached on disk,
// without starting a transcode.
func (s *Service) LookupLow(track *model.Track) (Result, bool) {
	if s == nil || !s.enabled || track == nil || !s.NeedsLow(track) {
		return Result{}, false
	}
	dst := s.cachePath(track, s.profile())
	st, err := os.Stat(dst)
	if err != nil || st.Size() <= 0 {
		return Result{}, false
	}
	r := s.baseResult(StateReady)
	r.Path = dst
	r.Size = st.Size()
	r.Cached = true
	return r, true
}

// LowStream streams the low-bitrate variant of a track while ffmpeg produces it.
// The same bytes are written to a temp file and promoted to the cache path once
// ffmpeg finishes successfully, so later plays are served from disk.
type LowStream struct {
	svc     *Service
	cmd     *exec.Cmd
	stdout  io.ReadCloser
	tmpPath string
	dst     string
	call    *call
	stderr  *strings.Builder

	mu       sync.Mutex
	tmp      *os.File
	total    int64
	finished bool
	once     sync.Once
}

// OpenLowStream starts a streaming transcode for track, returning a reader that
// yields the low variant's bytes as they are produced. The caller must Close the
// stream when done; the cache file is only kept when the transcode completed.
func (s *Service) OpenLowStream(ctx context.Context, track *model.Track, absPath string) (*LowStream, error) {
	if s == nil || !s.enabled || !s.ffmpegOK {
		return nil, errors.New("transcode unavailable")
	}
	if track == nil || !s.NeedsLow(track) {
		return nil, errors.New("low variant not needed")
	}
	prof := s.profile()
	dst := s.cachePath(track, prof)

	select {
	case s.sem <- struct{}{}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}

	tmpPath := fmt.Sprintf("%s.%d.tmp", dst, time.Now().UnixNano())
	tmpFile, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		<-s.sem
		return nil, err
	}

	cmd := exec.Command(s.ffmpegPath, s.ffmpegArgs(absPath, "pipe:1", prof)...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		<-s.sem
		_ = tmpFile.Close()
		_ = os.Remove(tmpPath)
		return nil, err
	}
	var stderr strings.Builder
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		<-s.sem
		_ = tmpFile.Close()
		_ = os.Remove(tmpPath)
		return nil, err
	}

	c := &call{done: make(chan struct{})}
	s.mu.Lock()
	// 覆盖同名 inflight 登记：等待方（如分片缓存下载）等本次转码完成后直接读缓存文件。
	s.inflight[dst] = c
	s.mu.Unlock()

	return &LowStream{
		svc:     s,
		cmd:     cmd,
		stdout:  stdout,
		tmpPath: tmpPath,
		dst:     dst,
		call:    c,
		stderr:  &stderr,
		tmp:     tmpFile,
	}, nil
}

// Read yields transcoded bytes and mirrors them into the cache temp file.
func (ls *LowStream) Read(p []byte) (int, error) {
	n, err := ls.stdout.Read(p)
	if n > 0 {
		ls.mu.Lock()
		ls.total += int64(n)
		tmp := ls.tmp
		ls.mu.Unlock()
		if tmp != nil {
			if _, werr := tmp.Write(p[:n]); werr != nil {
				// 写缓存失败不影响本次播放，放弃落盘即可。
				ls.mu.Lock()
				if ls.tmp == tmp {
					ls.tmp = nil
				}
				ls.mu.Unlock()
				_ = tmp.Close()
				_ = os.Remove(ls.tmpPath)
			}
		}
	}
	if err != nil {
		ls.finish(err == io.EOF)
	}
	return n, err
}

// Close stops the transcode (if still running) and discards an incomplete cache file.
func (ls *LowStream) Close() error {
	if ls == nil {
		return nil
	}
	if ls.cmd != nil && ls.cmd.Process != nil {
		_ = ls.cmd.Process.Kill()
	}
	ls.finish(false)
	return nil
}

func (ls *LowStream) finish(success bool) {
	ls.once.Do(func() {
		waitErr := ls.cmd.Wait()
		ls.mu.Lock()
		tmp := ls.tmp
		ls.tmp = nil
		total := ls.total
		ls.finished = true
		ls.mu.Unlock()
		if tmp != nil {
			_ = tmp.Close()
		}

		res := ls.svc.baseResult(StateFailed)
		if success && waitErr == nil && total > 0 {
			if err := os.Rename(ls.tmpPath, ls.dst); err == nil {
				now := time.Now()
				_ = os.Chtimes(ls.dst, now, now)
				ls.svc.evict(ls.dst)
				res = ls.svc.baseResult(StateReady)
				res.Path = ls.dst
				res.Size = total
			} else {
				res.Err = err
			}
		} else if waitErr != nil {
			res.Err = waitErr
			if msg := strings.TrimSpace(ls.stderr.String()); msg != "" {
				if len(msg) > 300 {
					msg = msg[:300]
				}
				res.Err = fmt.Errorf("ffmpeg: %v: %s", waitErr, msg)
			}
		} else if success && total <= 0 {
			res.Err = errors.New("ffmpeg produced empty output")
		}
		if res.State != StateReady {
			_ = os.Remove(ls.tmpPath)
		}

		ls.svc.mu.Lock()
		if ls.svc.inflight[ls.dst] == ls.call {
			delete(ls.svc.inflight, ls.dst)
		}
		ls.svc.mu.Unlock()
		ls.call.res = res
		close(ls.call.done)
		<-ls.svc.sem
	})
}

// evict removes oldest variants (by ModTime) until the cache fits MaxBytes.
func (s *Service) evict(keep string) {
	s.evictMu.Lock()
	defer s.evictMu.Unlock()
	entries, err := os.ReadDir(s.dir)
	if err != nil {
		return
	}
	type item struct {
		path string
		size int64
		mod  time.Time
	}
	var items []item
	var total int64
	for _, e := range entries {
		if e.IsDir() || strings.HasSuffix(e.Name(), ".tmp") {
			continue
		}
		info, err := e.Info()
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		items = append(items, item{
			path: filepath.Join(s.dir, e.Name()),
			size: info.Size(),
			mod:  info.ModTime(),
		})
		total += info.Size()
	}
	if total <= s.maxBytes {
		return
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].mod.Equal(items[j].mod) {
			return items[i].path < items[j].path
		}
		return items[i].mod.Before(items[j].mod)
	})
	for _, it := range items {
		if total <= s.maxBytes {
			break
		}
		if it.path == keep {
			continue
		}
		if err := os.Remove(it.path); err == nil {
			total -= it.size
		}
	}
}

func (s *Service) Status() Status {
	st := Status{Profiles: []Profile{}}
	if s == nil {
		return st
	}
	st.Enabled = s.enabled
	st.Available = s.Available()
	st.Profiles = []Profile{s.profile()}
	st.MaxBytes = s.maxBytes
	if entries, err := os.ReadDir(s.dir); err == nil {
		for _, e := range entries {
			if e.IsDir() || strings.HasSuffix(e.Name(), ".tmp") {
				continue
			}
			info, err := e.Info()
			if err != nil || !info.Mode().IsRegular() {
				continue
			}
			st.CachedBytes += info.Size()
			st.CachedCount++
		}
	}
	s.mu.Lock()
	st.Inflight = len(s.inflight)
	s.mu.Unlock()
	return st
}
