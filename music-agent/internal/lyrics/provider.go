package lyrics

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"music-agent/internal/model"
)

// ErrRateLimited is returned when lrclib.net answers HTTP 429.
var ErrRateLimited = errors.New("lrclib rate limited")

// Result is the provider-level lyrics lookup result before persistence.
type Result struct {
	Status        string
	Synced        bool
	Lines         []Line
	MatchedTitle  string
	MatchedArtist string
}

// Provider fetches lyrics for a track from an external source.
type Provider interface {
	Fetch(ctx context.Context, track model.Track) (*Result, error)
}

type rateLimiter struct {
	mu       sync.Mutex
	interval time.Duration
	next     time.Time
}

func newRateLimiter(interval time.Duration) *rateLimiter {
	if interval <= 0 {
		interval = 500 * time.Millisecond
	}
	return &rateLimiter{interval: interval}
}

func (r *rateLimiter) Wait(ctx context.Context) error {
	r.mu.Lock()
	now := time.Now()
	if r.next.Before(now) {
		r.next = now
	}
	wait := time.Until(r.next)
	r.next = r.next.Add(r.interval)
	r.mu.Unlock()
	if wait <= 0 {
		return nil
	}
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

// LRCLIBProvider queries the public lrclib.net API with polite rate limiting.
type LRCLIBProvider struct {
	client    *http.Client
	baseURL   string
	userAgent string
	limiter   *rateLimiter
}

// NewLRCLIBProvider creates a provider with the given minimum interval between
// outgoing HTTP requests.
func NewLRCLIBProvider(interval time.Duration) *LRCLIBProvider {
	return newLRCLIBProvider("https://lrclib.net", interval, &http.Client{Timeout: 8 * time.Second})
}

func newLRCLIBProvider(baseURL string, interval time.Duration, client *http.Client) *LRCLIBProvider {
	if client == nil {
		client = &http.Client{Timeout: 8 * time.Second}
	}
	return &LRCLIBProvider{
		client:    client,
		baseURL:   strings.TrimRight(baseURL, "/"),
		userAgent: "LocalMusicAgent/0.1.0 (https://github.com/lelezhangzhao/music)",
		limiter:   newRateLimiter(interval),
	}
}

type lrclibItem struct {
	ID           int64   `json:"id"`
	TrackName    string  `json:"trackName"`
	ArtistName   string  `json:"artistName"`
	Name         string  `json:"name"`
	Duration     float64 `json:"duration"`
	Instrumental bool    `json:"instrumental"`
	SyncedLyrics string  `json:"syncedLyrics"`
	PlainLyrics  string  `json:"plainLyrics"`
}

type lyricsQuery struct {
	Title  string
	Artist string
}

func (p *LRCLIBProvider) Fetch(ctx context.Context, track model.Track) (*Result, error) {
	queries := buildQueries(track)
	if len(queries) == 0 {
		return &Result{Status: StatusNotFound}, nil
	}
	duration := track.Duration
	if duration > 0 {
		for _, q := range queries {
			item, err := p.getExact(ctx, q, duration)
			if err != nil {
				return nil, err
			}
			if item != nil {
				if res := resultFromItem(*item); res != nil {
					return res, nil
				}
			}
		}
	}
	for _, q := range queries {
		items, err := p.search(ctx, q)
		if err != nil {
			return nil, err
		}
		if best := pickBestLrclibCandidate(items, duration); best != nil {
			if res := resultFromItem(*best); res != nil {
				return res, nil
			}
		}
	}
	return &Result{Status: StatusNotFound}, nil
}

func (p *LRCLIBProvider) getExact(ctx context.Context, q lyricsQuery, durationSec float64) (*lrclibItem, error) {
	if durationSec <= 0 {
		return nil, nil
	}
	params := url.Values{}
	params.Set("track_name", q.Title)
	params.Set("artist_name", q.Artist)
	params.Set("duration", strconv.FormatInt(int64(math.Round(durationSec)), 10))
	var item lrclibItem
	status, err := p.getJSON(ctx, "/api/get", params, &item)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, nil
	}
	return &item, nil
}

func (p *LRCLIBProvider) search(ctx context.Context, q lyricsQuery) ([]lrclibItem, error) {
	params := url.Values{}
	params.Set("track_name", q.Title)
	params.Set("artist_name", q.Artist)
	var items []lrclibItem
	status, err := p.getJSON(ctx, "/api/search", params, &items)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, nil
	}
	return items, nil
}

func (p *LRCLIBProvider) getJSON(ctx context.Context, path string, params url.Values, out any) (int, error) {
	if err := p.limiter.Wait(ctx); err != nil {
		return 0, err
	}
	endpoint := p.baseURL + path
	if encoded := params.Encode(); encoded != "" {
		endpoint += "?" + encoded
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return 0, err
	}
	req.Header.Set("User-Agent", p.userAgent)
	req.Header.Set("Accept", "application/json")
	resp, err := p.client.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusOK:
		if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
			return resp.StatusCode, fmt.Errorf("decode lrclib response: %w", err)
		}
		return resp.StatusCode, nil
	case http.StatusBadRequest, http.StatusNotFound:
		_, _ = io.Copy(io.Discard, resp.Body)
		return resp.StatusCode, nil
	case http.StatusTooManyRequests:
		_, _ = io.Copy(io.Discard, resp.Body)
		return resp.StatusCode, ErrRateLimited
	default:
		_, _ = io.Copy(io.Discard, resp.Body)
		return resp.StatusCode, fmt.Errorf("lrclib http %d", resp.StatusCode)
	}
}

func resultFromItem(item lrclibItem) *Result {
	title := strings.TrimSpace(item.TrackName)
	if title == "" {
		title = strings.TrimSpace(item.Name)
	}
	artist := strings.TrimSpace(item.ArtistName)
	syncedRaw := strings.TrimSpace(item.SyncedLyrics)
	plainRaw := strings.TrimSpace(item.PlainLyrics)
	if syncedRaw != "" {
		synced, lines := Parse(syncedRaw)
		if len(lines) > 0 {
			return &Result{
				Status:        StatusOK,
				Synced:        synced,
				Lines:         lines,
				MatchedTitle:  title,
				MatchedArtist: artist,
			}
		}
	}
	if plainRaw != "" {
		_, lines := Parse(plainRaw)
		if len(lines) > 0 {
			return &Result{
				Status:        StatusOK,
				Synced:        false,
				Lines:         lines,
				MatchedTitle:  title,
				MatchedArtist: artist,
			}
		}
	}
	if item.Instrumental {
		return &Result{Status: StatusInstrumental, MatchedTitle: title, MatchedArtist: artist}
	}
	return nil
}

func pickBestLrclibCandidate(items []lrclibItem, trackDurationSec float64) *lrclibItem {
	if len(items) == 0 {
		return nil
	}
	hasSynced := func(i lrclibItem) bool { return strings.TrimSpace(i.SyncedLyrics) != "" }
	hasPlain := func(i lrclibItem) bool { return strings.TrimSpace(i.PlainLyrics) != "" }
	isInstrumental := func(i lrclibItem) bool { return i.Instrumental }

	filter := func(pred func(lrclibItem) bool) []lrclibItem {
		out := make([]lrclibItem, 0, len(items))
		for _, it := range items {
			if pred(it) {
				out = append(out, it)
			}
		}
		return out
	}
	pool := filter(func(i lrclibItem) bool { return hasSynced(i) && !isInstrumental(i) })
	if len(pool) == 0 {
		pool = filter(hasSynced)
	}
	if len(pool) == 0 {
		pool = filter(func(i lrclibItem) bool { return hasPlain(i) && !isInstrumental(i) })
	}
	if len(pool) == 0 {
		pool = filter(hasPlain)
	}
	if len(pool) == 0 {
		pool = filter(isInstrumental)
	}
	if len(pool) == 0 {
		return nil
	}
	if len(pool) == 1 || trackDurationSec <= 0 {
		best := pool[0]
		return &best
	}
	best := pool[0]
	bestDiff := math.Inf(1)
	for _, it := range pool {
		if it.Duration <= 0 {
			continue
		}
		diff := math.Abs(it.Duration - trackDurationSec)
		if diff < bestDiff {
			bestDiff = diff
			best = it
		}
	}
	return &best
}

var (
	titleBracketRe = regexp.MustCompile(`[\(（\[【][^\)）\]】]*[\)）\]】]`)
	spaceRe        = regexp.MustCompile(`\s+`)
	artistSplitRe  = regexp.MustCompile(`(?i)\s*(?:/|、|&|,|，|;|；|\bfeat\.?|\bft\.?|\bwith\b)\s*`)
)

func buildQueries(track model.Track) []lyricsQuery {
	rawTitle := strings.TrimSpace(track.Title)
	rawArtist := strings.TrimSpace(track.Artist)
	cleanedTitle := cleanTitle(rawTitle)
	primaryArtist := primaryArtist(track)
	out := make([]lyricsQuery, 0, 4)
	seen := make(map[lyricsQuery]bool, 4)
	add := func(title, artist string) {
		if title == "" || artist == "" {
			return
		}
		q := lyricsQuery{Title: title, Artist: artist}
		if seen[q] {
			return
		}
		seen[q] = true
		out = append(out, q)
	}
	add(rawTitle, rawArtist)
	add(cleanedTitle, rawArtist)
	add(rawTitle, primaryArtist)
	add(cleanedTitle, primaryArtist)
	if len(out) > 3 {
		out = out[:3]
	}
	return out
}

func cleanTitle(title string) string {
	title = strings.TrimSpace(title)
	if title == "" {
		return ""
	}
	cleaned := strings.TrimSpace(spaceRe.ReplaceAllString(titleBracketRe.ReplaceAllString(title, " "), " "))
	if cleaned == "" {
		return title
	}
	return cleaned
}

func primaryArtist(track model.Track) string {
	for _, artist := range track.Artists {
		if name := strings.TrimSpace(artist); name != "" {
			return name
		}
	}
	raw := strings.TrimSpace(track.Artist)
	if raw == "" {
		return ""
	}
	parts := artistSplitRe.Split(raw, -1)
	for _, part := range parts {
		if name := strings.TrimSpace(part); name != "" {
			return name
		}
	}
	return raw
}
