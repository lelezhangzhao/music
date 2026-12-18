package library

import (
	"crypto/sha1"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"sync"
	"sync/atomic"

	_ "modernc.org/sqlite"

	"music-agent/internal/model"
)

const schemaVersion = "3"

// trackBuildVersion is bumped whenever buildTrack output changes so that the
// next Scan rebuilds metadata from files without wiping the tracks table.
const trackBuildVersion = "5"

const schema = `
CREATE TABLE IF NOT EXISTS tracks (
	id TEXT PRIMARY KEY,
	rid TEXT NOT NULL DEFAULT '',
	title TEXT NOT NULL DEFAULT '',
	artist TEXT NOT NULL DEFAULT '',
	album TEXT NOT NULL DEFAULT '',
	ext TEXT NOT NULL DEFAULT '',
	size INTEGER NOT NULL DEFAULT 0,
	mtime INTEGER NOT NULL DEFAULT 0,
	duration REAL NOT NULL DEFAULT 0,
	rel_path TEXT NOT NULL UNIQUE,
	lang TEXT NOT NULL DEFAULT '',
	category TEXT NOT NULL DEFAULT '',
	artists TEXT NOT NULL DEFAULT '',
	composer TEXT NOT NULL DEFAULT '',
	genre TEXT NOT NULL DEFAULT '',
	year INTEGER NOT NULL DEFAULT 0,
	tags TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS meta (
	key TEXT PRIMARY KEY,
	value TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS lyrics (
	track_id TEXT PRIMARY KEY,
	status TEXT NOT NULL DEFAULT '',
	source TEXT NOT NULL DEFAULT '',
	synced INTEGER NOT NULL DEFAULT 0,
	lines TEXT NOT NULL DEFAULT '',
	matched_title TEXT NOT NULL DEFAULT '',
	matched_artist TEXT NOT NULL DEFAULT '',
	version INTEGER NOT NULL DEFAULT 1,
	updated_at INTEGER NOT NULL DEFAULT 0,
	checked_at INTEGER NOT NULL DEFAULT 0,
	last_error TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_lyrics_status ON lyrics(status);`

var supportedExt = map[string]bool{
	"mp3": true, "flac": true, "wav": true, "aac": true, "m4a": true, "ogg": true,
}

type ScanResult struct {
	Added   []model.Track
	Updated []model.Track
	Removed []string
}

func (r ScanResult) Empty() bool {
	return len(r.Added) == 0 && len(r.Updated) == 0 && len(r.Removed) == 0
}

type Library struct {
	root    string
	db      *sql.DB
	meta    map[string]ExcelMeta
	mu      sync.RWMutex
	tracks  map[string]model.Track
	rels    map[string]string
	version atomic.Int64
}

func Open(root, dbPath, excelPath string) (*Library, error) {
	root = filepath.Clean(root)
	if st, err := os.Stat(root); err != nil || !st.IsDir() {
		return nil, fmt.Errorf("library dir unavailable: %s", root)
	}
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o755); err != nil {
		return nil, err
	}
	dsn := fmt.Sprintf("file:%s?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)", dbPath)
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, fmt.Errorf("init schema: %w", err)
	}
	if err := migrateColumns(db); err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate schema: %w", err)
	}
	if err := resetOnVersionChange(db); err != nil {
		db.Close()
		return nil, fmt.Errorf("schema version: %w", err)
	}

	l := &Library{
		root:   root,
		db:     db,
		meta:   map[string]ExcelMeta{},
		tracks: map[string]model.Track{},
		rels:   map[string]string{},
	}
	l.version.Store(1)

	if excelPath != "" {
		meta, err := LoadExcelMeta(excelPath)
		if err != nil {
			log.Printf("library: excel metadata disabled (%v)", err)
		} else {
			l.meta = meta
			log.Printf("library: loaded %d excel metadata rows", len(meta))
		}
	}
	if err := l.loadDB(); err != nil {
		db.Close()
		return nil, err
	}
	log.Printf("library: loaded %d tracks from db", len(l.tracks))
	return l, nil
}

func (l *Library) Close() error { return l.db.Close() }

func migrateColumns(db *sql.DB) error {
	rows, err := db.Query(`PRAGMA table_info(tracks)`)
	if err != nil {
		return err
	}
	cols := map[string]bool{}
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			rows.Close()
			return err
		}
		cols[name] = true
	}
	if err := rows.Close(); err != nil {
		return err
	}
	additions := []struct{ name, ddl string }{
		{"lang", "TEXT NOT NULL DEFAULT ''"},
		{"category", "TEXT NOT NULL DEFAULT ''"},
		{"artists", "TEXT NOT NULL DEFAULT ''"},
		{"composer", "TEXT NOT NULL DEFAULT ''"},
		{"genre", "TEXT NOT NULL DEFAULT ''"},
		{"year", "INTEGER NOT NULL DEFAULT 0"},
		{"tags", "TEXT NOT NULL DEFAULT ''"},
	}
	for _, a := range additions {
		if cols[a.name] {
			continue
		}
		if _, err := db.Exec(`ALTER TABLE tracks ADD COLUMN ` + a.name + ` ` + a.ddl); err != nil {
			return err
		}
	}
	return nil
}

func resetOnVersionChange(db *sql.DB) error {
	var current string
	err := db.QueryRow(`SELECT value FROM meta WHERE key = 'schema_version'`).Scan(&current)
	if err != nil && err != sql.ErrNoRows {
		return err
	}
	if current == schemaVersion {
		return nil
	}
	if _, err := db.Exec(`DELETE FROM tracks`); err != nil {
		return err
	}
	_, err = db.Exec(`INSERT INTO meta (key, value) VALUES ('schema_version', ?)
		ON CONFLICT(key) DO UPDATE SET value=excluded.value`, schemaVersion)
	return err
}

func (l *Library) loadDB() error {
	rows, err := l.db.Query(`SELECT id, rid, title, artist, album, ext, size, mtime, duration,
		lang, category, artists, composer, genre, year, tags, rel_path FROM tracks`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var t model.Track
		var rel, artistsJSON, tagsJSON string
		if err := rows.Scan(&t.ID, &t.RID, &t.Title, &t.Artist, &t.Album, &t.Ext, &t.Size, &t.Mtime, &t.Duration,
			&t.Lang, &t.Category, &artistsJSON, &t.Composer, &t.Genre, &t.Year, &tagsJSON, &rel); err != nil {
			return err
		}
		t.Artists = unmarshalStrings(artistsJSON)
		t.Tags = unmarshalStrings(tagsJSON)
		l.tracks[t.ID] = t
		l.rels[t.ID] = rel
	}
	return rows.Err()
}

func marshalStrings(v []string) string {
	if len(v) == 0 {
		return ""
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return ""
	}
	return string(raw)
}

func unmarshalStrings(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	var out []string
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		return nil
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func trackID(rel string) string {
	sum := sha1.Sum([]byte(rel))
	return hex.EncodeToString(sum[:8])
}

func (l *Library) needsRebuild() bool {
	if l.db == nil {
		return false
	}
	var v string
	err := l.db.QueryRow(`SELECT value FROM meta WHERE key = 'track_build_version'`).Scan(&v)
	if err == sql.ErrNoRows {
		return true
	}
	if err != nil {
		log.Printf("library: read build version: %v", err)
		return false
	}
	return v != trackBuildVersion
}

func (l *Library) markBuildVersion() error {
	if l.db == nil {
		return nil
	}
	_, err := l.db.Exec(`INSERT INTO meta (key, value) VALUES ('track_build_version', ?)
		ON CONFLICT(key) DO UPDATE SET value=excluded.value`, trackBuildVersion)
	return err
}

// Scan walks the library directory, updates metadata/SQLite and returns the diff.
func (l *Library) Scan() (ScanResult, error) {
	forceRebuild := l.needsRebuild()
	if forceRebuild {
		log.Printf("library: build version outdated, rebuilding metadata for all tracks")
	}
	type fileInfo struct {
		rel   string
		abs   string
		size  int64
		mtime int64
		ext   string
	}
	var files []fileInfo
	err := filepath.WalkDir(l.root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if path == l.root {
			return nil
		}
		rel, relErr := filepath.Rel(l.root, path)
		if relErr != nil {
			return nil
		}
		rel = filepath.ToSlash(rel)
		depth := strings.Count(rel, "/") + 1
		name := d.Name()
		if strings.HasPrefix(name, ".") {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			if depth >= 3 {
				return filepath.SkipDir
			}
			return nil
		}
		if depth > 3 {
			return nil
		}
		ext := strings.ToLower(strings.TrimPrefix(filepath.Ext(name), "."))
		if !supportedExt[ext] {
			return nil
		}
		info, infoErr := d.Info()
		if infoErr != nil {
			return nil
		}
		files = append(files, fileInfo{
			rel: rel, abs: path, size: info.Size(), mtime: info.ModTime().Unix(), ext: ext,
		})
		return nil
	})
	if err != nil {
		return ScanResult{}, err
	}

	var res ScanResult
	newTracks := make(map[string]model.Track, len(files))
	newRels := make(map[string]string, len(files))

	l.mu.RLock()
	oldTracks := l.tracks
	oldRels := l.rels
	l.mu.RUnlock()

	for _, f := range files {
		id := trackID(f.rel)
		if !forceRebuild {
			if old, ok := oldTracks[id]; ok && oldRels[id] == f.rel && old.Size == f.size && old.Mtime == f.mtime {
				newTracks[id] = old
				newRels[id] = f.rel
				continue
			}
		}
		t := l.buildTrack(id, f.rel, f.abs, f.ext, f.size, f.mtime)
		newTracks[id] = t
		newRels[id] = f.rel
		if old, ok := oldTracks[id]; ok {
			if trackChanged(old, t) {
				res.Updated = append(res.Updated, t)
			}
		} else {
			res.Added = append(res.Added, t)
		}
	}
	for id := range oldTracks {
		if _, ok := newTracks[id]; !ok {
			res.Removed = append(res.Removed, id)
		}
	}
	sort.Strings(res.Removed)

	if err := l.persist(res, newRels); err != nil {
		return res, err
	}
	if forceRebuild {
		if err := l.markBuildVersion(); err != nil {
			log.Printf("library: save build version: %v", err)
		}
	}
	l.mu.Lock()
	l.tracks = newTracks
	l.rels = newRels
	l.mu.Unlock()
	if !res.Empty() {
		l.version.Add(1)
	}
	return res, nil
}

func trackChanged(a, b model.Track) bool {
	return a.Title != b.Title || a.Artist != b.Artist || a.Album != b.Album ||
		a.RID != b.RID || a.Size != b.Size || a.Mtime != b.Mtime || a.Ext != b.Ext ||
		a.Lang != b.Lang || a.Category != b.Category || a.Composer != b.Composer ||
		a.Genre != b.Genre || a.Year != b.Year || a.Duration != b.Duration ||
		!reflect.DeepEqual(a.Artists, b.Artists) || !reflect.DeepEqual(a.Tags, b.Tags)
}

func (l *Library) buildTrack(id, rel, abs, ext string, size, mtime int64) model.Track {
	fileRID := filenameRID(rel)
	dirRID := folderRID(rel)
	rid := fileRID
	if rid == "" {
		rid = dirRID
	}
	base := filepath.Base(abs)
	ft, fa := ParseFilename(base)

	// A numeric prefix on the file name identifies one song and may use the
	// full Excel row (title/artist/lang/category).
	var meta ExcelMeta
	hasFileMeta := false
	if fileRID != "" {
		if m, ok := l.meta[fileRID]; ok {
			meta = m
			hasFileMeta = true
		}
	}
	// A numeric top-level directory is usually a collection/album: only inherit
	// its lang/category, never overwrite individual track titles/artists.
	var dirMeta ExcelMeta
	hasDirMeta := false
	if dirRID != "" && !hasFileMeta {
		if m, ok := l.meta[dirRID]; ok {
			dirMeta = m
			hasDirMeta = true
		}
	}

	tg := readAllTags(abs)
	title := ""
	artist := ""
	if hasFileMeta {
		title = meta.Title
		artist = meta.Artist
	}
	if title == "" {
		title = tg.Title
	}
	if title == "" {
		title = ft
	}
	if artist == "" {
		artist = tg.Artist
	}
	if artist == "" {
		artist = fa
	}
	if title == "" {
		title = strings.TrimSuffix(base, filepath.Ext(base))
	}
	if artist == "" {
		artist = "未知歌手"
	}
	lang, category := "", ""
	if hasFileMeta {
		lang = meta.Lang
		category = meta.Category
	} else if hasDirMeta {
		lang = dirMeta.Lang
		category = dirMeta.Category
	}
	lang = normalizeLang(lang)
	category = strings.TrimSpace(category)
	if lang == "" {
		lyricsStatus, lyricsLines := l.lyricsHint(id)
		lang = inferLang(title, artist, tg.Album, tg.Genre, category, lyricsStatus, lyricsLines)
	}
	tags := deriveTags(title, artist, tg.Album, tg.Genre, category, lang, rel)
	return model.Track{
		ID: id, RID: rid, Title: title, Artist: artist, Album: tg.Album,
		Ext: ext, Size: size, Mtime: mtime,
		Lang: lang, Category: category, Artists: splitArtists(artist),
		Composer: tg.Composer, Genre: tg.Genre, Year: tg.Year, Tags: tags,
	}
}

func (l *Library) lyricsHint(trackID string) (status, lines string) {
	if l.db == nil {
		return "", ""
	}
	err := l.db.QueryRow(`SELECT status, lines FROM lyrics WHERE track_id = ?`, trackID).Scan(&status, &lines)
	if err != nil {
		return "", ""
	}
	return status, lines
}

func (l *Library) persist(res ScanResult, newRels map[string]string) error {
	if res.Empty() {
		return nil
	}
	tx, err := l.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()

	for _, id := range res.Removed {
		if _, err := tx.Exec(`DELETE FROM tracks WHERE id = ?`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM lyrics WHERE track_id = ?`, id); err != nil {
			return err
		}
	}
	if len(res.Added)+len(res.Updated) > 0 {
		stmt, err := tx.Prepare(`INSERT INTO tracks
			(id, rid, title, artist, album, ext, size, mtime, duration, rel_path,
			 lang, category, artists, composer, genre, year, tags)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(id) DO UPDATE SET
				rid=excluded.rid, title=excluded.title, artist=excluded.artist, album=excluded.album,
				ext=excluded.ext, size=excluded.size, mtime=excluded.mtime, duration=excluded.duration,
				rel_path=excluded.rel_path, lang=excluded.lang, category=excluded.category,
				artists=excluded.artists, composer=excluded.composer, genre=excluded.genre,
				year=excluded.year, tags=excluded.tags`)
		if err != nil {
			return err
		}
		defer stmt.Close()
		write := func(t model.Track) error {
			rel := newRels[t.ID]
			if rel == "" {
				return fmt.Errorf("missing rel path for track %s", t.ID)
			}
			_, err := stmt.Exec(t.ID, t.RID, t.Title, t.Artist, t.Album, t.Ext, t.Size, t.Mtime, t.Duration, rel,
				t.Lang, t.Category, marshalStrings(t.Artists), t.Composer, t.Genre, t.Year, marshalStrings(t.Tags))
			return err
		}
		for _, t := range res.Added {
			if err := write(t); err != nil {
				return err
			}
		}
		for _, t := range res.Updated {
			if err := write(t); err != nil {
				return err
			}
		}
	}
	return tx.Commit()
}

func (l *Library) Version() int64 { return l.version.Load() }

// DB exposes the underlying SQLite connection for companion stores such as lyrics.
func (l *Library) DB() *sql.DB { return l.db }

// Track returns a copy of the track metadata for id.
func (l *Library) Track(id string) (*model.Track, bool) {
	l.mu.RLock()
	t, ok := l.tracks[id]
	l.mu.RUnlock()
	if !ok {
		return nil, false
	}
	copy := t
	return &copy, true
}

func (l *Library) Count() int {
	l.mu.RLock()
	defer l.mu.RUnlock()
	return len(l.tracks)
}

func (l *Library) AllTracks() []model.Track {
	l.mu.RLock()
	out := make([]model.Track, 0, len(l.tracks))
	for _, t := range l.tracks {
		out = append(out, t)
	}
	l.mu.RUnlock()
	sort.Slice(out, func(i, j int) bool {
		if out[i].Artist != out[j].Artist {
			return out[i].Artist < out[j].Artist
		}
		if out[i].Title != out[j].Title {
			return out[i].Title < out[j].Title
		}
		return out[i].ID < out[j].ID
	})
	return out
}

// Open returns a track and its absolute path inside the library root.
func (l *Library) Open(id string) (*model.Track, string, error) {
	l.mu.RLock()
	t, ok := l.tracks[id]
	rel := l.rels[id]
	l.mu.RUnlock()
	if !ok || rel == "" {
		return nil, "", os.ErrNotExist
	}
	abs := filepath.Clean(filepath.Join(l.root, filepath.FromSlash(rel)))
	if abs != l.root && !strings.HasPrefix(abs, l.root+string(os.PathSeparator)) {
		return nil, "", os.ErrNotExist
	}
	if _, err := os.Stat(abs); err != nil {
		return nil, "", err
	}
	return &t, abs, nil
}
