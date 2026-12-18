package library

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"path"
	"sort"
	"strings"
	"time"
	"unicode/utf8"
)

var enrichHTTPClient = &http.Client{Timeout: 8 * time.Second}

type onlineSong struct {
	Title  string
	Artist string
}

type onlineMatch struct {
	title    string
	artist   string
	rank     int
	combined bool
}

type enrichMatch struct {
	title    string
	artist   string
	source   string
	combined bool
}

var genericOnlineArtists = map[string]bool{
	"群星": true, "华语群星": true, "儿歌": true, "网络歌手": true, "未知歌手": true,
	"未知艺人": true, "unknown": true, "unknown artist": true, "various artists": true,
	"various": true, "群星合集": true,
}

func isGenericOnlineArtist(a string) bool {
	if a == "" {
		return true
	}
	if genericOnlineArtists[strings.ToLower(strings.TrimSpace(a))] {
		return true
	}
	if junkExact[strings.ToLower(strings.TrimSpace(a))] || hasArtistJunk(a) {
		return true
	}
	return false
}

func httpGetJSON(ctx context.Context, rawURL, referer string, out any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36")
	req.Header.Set("Referer", referer)
	resp, err := enrichHTTPClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("http %d", resp.StatusCode)
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

func searchQQ(ctx context.Context, q string) ([]onlineSong, error) {
	u := "https://c.y.qq.com/soso/fcgi-bin/client_search_cp?w=" + url.QueryEscape(q) +
		"&format=json&n=5&p=1&cr=1&new_json=1"
	var resp struct {
		Data struct {
			Song struct {
				List []struct {
					Title    string `json:"title"`
					SongName string `json:"songname"`
					Singer   []struct {
						Name string `json:"name"`
					} `json:"singer"`
				} `json:"list"`
			} `json:"song"`
		} `json:"data"`
	}
	if err := httpGetJSON(ctx, u, "https://y.qq.com/", &resp); err != nil {
		return nil, err
	}
	out := make([]onlineSong, 0, len(resp.Data.Song.List))
	for _, s := range resp.Data.Song.List {
		title := s.Title
		if title == "" {
			title = s.SongName
		}
		names := make([]string, 0, len(s.Singer))
		for _, sg := range s.Singer {
			if strings.TrimSpace(sg.Name) != "" {
				names = append(names, strings.TrimSpace(sg.Name))
			}
		}
		out = append(out, onlineSong{Title: title, Artist: strings.Join(names, " / ")})
	}
	return out, nil
}

func searchNetEase(ctx context.Context, q string) ([]onlineSong, error) {
	u := "https://music.163.com/api/cloudsearch/pc?s=" + url.QueryEscape(q) + "&type=1&limit=5&offset=0"
	var resp struct {
		Result struct {
			Songs []struct {
				Name   string `json:"name"`
				Artist []struct {
					Name string `json:"name"`
				} `json:"ar"`
			} `json:"songs"`
		} `json:"result"`
	}
	if err := httpGetJSON(ctx, u, "https://music.163.com/", &resp); err != nil {
		return nil, err
	}
	out := make([]onlineSong, 0, len(resp.Result.Songs))
	for _, s := range resp.Result.Songs {
		names := make([]string, 0, len(s.Artist))
		for _, ar := range s.Artist {
			if strings.TrimSpace(ar.Name) != "" {
				names = append(names, strings.TrimSpace(ar.Name))
			}
		}
		out = append(out, onlineSong{Title: s.Name, Artist: strings.Join(names, " / ")})
	}
	return out, nil
}

func matchSource(list []onlineSong, qn string) (onlineMatch, bool) {
	for rank, s := range list {
		ct := cleanTitle(s.Title)
		ar := cleanArtist(s.Artist, false)
		if ct == "" || ar == "" || isGenericOnlineArtist(ar) {
			continue
		}
		nct := normCmp(ct)
		nar := normCmp(ar)
		if nct == "" || nar == "" {
			continue
		}
		if nct == qn {
			return onlineMatch{title: ct, artist: ar, rank: rank, combined: false}, true
		}
		if utf8.RuneCountInString(nct) >= 2 && utf8.RuneCountInString(nar) >= 2 {
			if nct+nar == qn || nar+nct == qn {
				return onlineMatch{title: ct, artist: ar, rank: rank, combined: true}, true
			}
		}
	}
	return onlineMatch{}, false
}

func chooseAgreedArtist(a, b string) string {
	if artistMatches(a, b) {
		at := artistTokens(a)
		bt := artistTokens(b)
		if len(bt) > len(at) {
			return b
		}
		if len(at) > len(bt) {
			return a
		}
		if utf8.RuneCountInString(b) > utf8.RuneCountInString(a) {
			return b
		}
	}
	return a
}

// matchOnline matches search results from QQ Music and NetEase with strict
// high-confidence rules: exact normalized title match (or a combined
// "artist title" title), cross-source artist agreement, or a rank-1 match on
// one source against a much weaker match on the other.
func matchOnline(q string, qq, ne []onlineSong) (enrichMatch, bool) {
	qn := normCmp(q)
	if qn == "" {
		return enrichMatch{}, false
	}
	qm, qok := matchSource(qq, qn)
	nm, nok := matchSource(ne, qn)
	fromMatch := func(m onlineMatch, source string) enrichMatch {
		return enrichMatch{title: m.title, artist: m.artist, source: source, combined: m.combined}
	}
	if qok && nok {
		if artistMatches(qm.artist, nm.artist) {
			artist := chooseAgreedArtist(qm.artist, nm.artist)
			res := enrichMatch{artist: artist, source: "qq+netease"}
			if qm.combined && nm.combined {
				res.combined = true
				res.title = cleanTitle(qm.title)
			} else if qm.combined {
				res.combined = true
				res.title = cleanTitle(qm.title)
			} else if nm.combined {
				res.combined = true
				res.title = cleanTitle(nm.title)
			} else {
				res.title = cleanTitle(qm.title)
			}
			return res, true
		}
		if qm.rank == 0 && nm.rank >= 3 {
			return fromMatch(qm, "qq"), true
		}
		if nm.rank == 0 && qm.rank >= 3 {
			return fromMatch(nm, "netease"), true
		}
		return enrichMatch{}, false
	}
	if qok && qm.rank == 0 {
		return fromMatch(qm, "qq"), true
	}
	if nok && nm.rank == 0 {
		return fromMatch(nm, "netease"), true
	}
	return enrichMatch{}, false
}

// lookupOnline queries both sources. netErr is true when both requests failed
// at the network/decoding level (so results should not be cached as misses).
func lookupOnline(ctx context.Context, q string) (m enrichMatch, ok bool, netErr bool) {
	qq, qErr := searchQQ(ctx, q)
	ne, nErr := searchNetEase(ctx, q)
	if qErr != nil && nErr != nil {
		return enrichMatch{}, false, true
	}
	m, ok = matchOnline(q, qq, ne)
	return m, ok, false
}

type missingTrack struct {
	rel    string
	title  string
	artist string
	size   int64
	mtime  int64
}

// MissingMetaCount returns how many tracks currently lack a usable title or artist.
func (l *Library) MissingMetaCount() int {
	l.mu.RLock()
	defer l.mu.RUnlock()
	n := 0
	for _, t := range l.tracks {
		if strings.TrimSpace(t.Artist) == "" || strings.TrimSpace(t.Title) == "" || isBadTitle(t.Title) {
			n++
		}
	}
	return n
}

const enrichMissCooldown = 7 * 24 * 3600

// EnrichMissing fills missing/bad title or artist from online music catalogs
// and stores the result as a persistent per-track override. limit <= 0 means
// process all currently missing tracks.
func (l *Library) EnrichMissing(ctx context.Context, limit int) (int, error) {
	if l.db == nil {
		return 0, nil
	}
	type missKey struct {
		rel   string
		size  int64
		mtime int64
	}
	misses := map[missKey]int64{}
	if rows, err := l.db.Query(`SELECT rel_path, size, mtime, checked_at FROM enrich_misses`); err == nil {
		for rows.Next() {
			var rel string
			var size, mtime, checked int64
			if err := rows.Scan(&rel, &size, &mtime, &checked); err == nil {
				misses[missKey{rel, size, mtime}] = checked
			}
		}
		rows.Close()
	}

	l.mu.RLock()
	rels := make(map[string]string, len(l.tracks))
	for id, rel := range l.rels {
		rels[id] = rel
	}
	var todo []missingTrack
	for id, t := range l.tracks {
		if strings.TrimSpace(t.Artist) != "" && strings.TrimSpace(t.Title) != "" && !isBadTitle(t.Title) {
			continue
		}
		rel := rels[id]
		if rel == "" {
			continue
		}
		if ov, ok := l.overrides[rel]; ok && ov.Size == t.Size && ov.Mtime == t.Mtime &&
			(ov.Artist != "" || ov.Title != "") && (ov.Artist != t.Artist || ov.Title != t.Title) {
			continue // override already stored, waiting for next Scan
		}
		todo = append(todo, missingTrack{rel: rel, title: t.Title, artist: t.Artist, size: t.Size, mtime: t.Mtime})
	}
	l.mu.RUnlock()
	sort.Slice(todo, func(i, j int) bool { return todo[i].rel < todo[j].rel })

	now := time.Now().Unix()
	applied := 0
	attempted := 0
	for _, tr := range todo {
		if ctx.Err() != nil {
			return applied, ctx.Err()
		}
		if limit > 0 && attempted >= limit {
			break
		}
		if checked, ok := misses[missKey{tr.rel, tr.size, tr.mtime}]; ok && now-checked < enrichMissCooldown {
			continue
		}
		q := strings.TrimSpace(tr.title)
		if q == "" || isBadTitle(q) {
			base := path.Base(tr.rel)
			if !strings.Contains(tr.rel, "/") {
				base = leadingRIDRe.ReplaceAllString(base, "")
			}
			q = cleanTitle(stemOf(base))
		}
		if normCmp(q) == "" {
			continue
		}
		attempted++
		m, ok, netErr := lookupOnline(ctx, q)
		if netErr {
			log.Printf("enrich: network error for %q, pausing", q)
			return applied, nil
		}
		if !ok {
			_, _ = l.db.Exec(`INSERT INTO enrich_misses (rel_path, size, mtime, checked_at) VALUES (?, ?, ?, ?)
				ON CONFLICT(rel_path) DO UPDATE SET size=excluded.size, mtime=excluded.mtime, checked_at=excluded.checked_at`,
				tr.rel, tr.size, tr.mtime, time.Now().Unix())
			select {
			case <-ctx.Done():
				return applied, ctx.Err()
			case <-time.After(180 * time.Millisecond):
			}
			continue
		}
		newTitle := tr.title
		if tr.title == "" || isBadTitle(tr.title) || m.combined {
			newTitle = m.title
		}
		if strings.TrimSpace(newTitle) == "" {
			newTitle = m.title
		}
		newArtist := m.artist
		if newTitle == "" || newArtist == "" {
			continue
		}
		ov := overrideRow{
			RelPath: tr.rel, Title: newTitle, Artist: newArtist, Source: m.source,
			Size: tr.size, Mtime: tr.mtime, UpdatedAt: time.Now().Unix(),
		}
		if _, err := l.db.Exec(`INSERT INTO track_overrides (rel_path, title, artist, source, size, mtime, updated_at)
			VALUES (?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(rel_path) DO UPDATE SET title=excluded.title, artist=excluded.artist,
				source=excluded.source, size=excluded.size, mtime=excluded.mtime, updated_at=excluded.updated_at`,
			ov.RelPath, ov.Title, ov.Artist, ov.Source, ov.Size, ov.Mtime, ov.UpdatedAt); err != nil {
			return applied, err
		}
		_, _ = l.db.Exec(`DELETE FROM enrich_misses WHERE rel_path = ?`, tr.rel)
		l.mu.Lock()
		l.overrides[ov.RelPath] = ov
		l.mu.Unlock()
		applied++
		log.Printf("enrich: %s -> %q / %q (%s)", tr.rel, newTitle, newArtist, m.source)
		select {
		case <-ctx.Done():
			return applied, ctx.Err()
		case <-time.After(180 * time.Millisecond):
		}
	}
	return applied, nil
}
