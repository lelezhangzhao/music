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
	"path"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"

	_ "modernc.org/sqlite"

	"music-agent/internal/model"
)

const schemaVersion = "3"

// trackBuildVersion is bumped whenever buildTrack output changes so that the
// next Scan rebuilds metadata from files without wiping the tracks table.
const trackBuildVersion = "13"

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
CREATE INDEX IF NOT EXISTS idx_lyrics_status ON lyrics(status);
CREATE TABLE IF NOT EXISTS track_overrides (
	rel_path TEXT PRIMARY KEY,
	title TEXT NOT NULL DEFAULT '',
	artist TEXT NOT NULL DEFAULT '',
	source TEXT NOT NULL DEFAULT '',
	size INTEGER NOT NULL DEFAULT 0,
	mtime INTEGER NOT NULL DEFAULT 0,
	updated_at INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS enrich_misses (
	rel_path TEXT PRIMARY KEY,
	size INTEGER NOT NULL DEFAULT 0,
	mtime INTEGER NOT NULL DEFAULT 0,
	checked_at INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS folder_meta (
	top TEXT PRIMARY KEY,
	orient TEXT NOT NULL DEFAULT '',
	single_song INTEGER NOT NULL DEFAULT 0,
	uniform_bad TEXT NOT NULL DEFAULT '',
	meta_artist TEXT NOT NULL DEFAULT '',
	updated_at INTEGER NOT NULL DEFAULT 0
);`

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

type overrideRow struct {
	RelPath   string
	Title     string
	Artist    string
	Source    string
	Size      int64
	Mtime     int64
	UpdatedAt int64
}

type Library struct {
	root    string
	db      *sql.DB
	meta    map[string]ExcelMeta
	scanMu  sync.Mutex
	mu      sync.RWMutex
	tracks  map[string]model.Track
	rels    map[string]string
	version atomic.Int64

	overrides map[string]overrideRow
	folders   map[string]folderInfo

	// onTrackUpdate 在单曲派生字段（lang/category/tags）被重算时回调，
	// 用于把变化同步给服务端。
	onTrackUpdate func(model.Track)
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
		root:      root,
		db:        db,
		meta:      map[string]ExcelMeta{},
		tracks:    map[string]model.Track{},
		rels:      map[string]string{},
		overrides: map[string]overrideRow{},
		folders:   map[string]folderInfo{},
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
	if err := l.loadOverridesAndFolders(); err != nil {
		db.Close()
		return nil, err
	}
	log.Printf("library: loaded %d tracks from db (%d overrides, %d folders)",
		len(l.tracks), len(l.overrides), len(l.folders))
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

func (l *Library) loadOverridesAndFolders() error {
	rows, err := l.db.Query(`SELECT rel_path, title, artist, source, size, mtime, updated_at FROM track_overrides`)
	if err != nil {
		return err
	}
	for rows.Next() {
		var ov overrideRow
		if err := rows.Scan(&ov.RelPath, &ov.Title, &ov.Artist, &ov.Source, &ov.Size, &ov.Mtime, &ov.UpdatedAt); err != nil {
			rows.Close()
			return err
		}
		l.overrides[ov.RelPath] = ov
	}
	if err := rows.Close(); err != nil {
		return err
	}
	rows, err = l.db.Query(`SELECT top, orient, single_song, uniform_bad, meta_artist FROM folder_meta`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var top, orient, ubJSON, metaArtist string
		var single int
		if err := rows.Scan(&top, &orient, &single, &ubJSON, &metaArtist); err != nil {
			return err
		}
		fi := folderInfo{
			Orient:     orient,
			SingleSong: single != 0,
			UniformBad: map[string]bool{},
			MetaArtist: metaArtist,
		}
		if strings.TrimSpace(ubJSON) != "" {
			var list []string
			if err := json.Unmarshal([]byte(ubJSON), &list); err == nil {
				for _, k := range list {
					fi.UniformBad[k] = true
				}
			}
		}
		l.folders[top] = fi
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

type scanFile struct {
	rel     string
	abs     string
	size    int64
	mtime   int64
	ext     string // lowercase extension without dot
	origExt string // extension with dot, original case
	base    string
	nested  bool
	top     string
	dir     string // slash-separated parent dir ("" for top-level)
}

type scanWork struct {
	f        *scanFile
	reusable bool
	old      model.Track
	oldRel   string
	tags     embeddedTags
	title    string
	artist   string
	src      string
	ov       *overrideRow
	finalRel string
}

// Scan walks the library directory, normalizes metadata, renames files to the
// canonical "歌名 - 歌手" format, updates SQLite and returns the diff.
func (l *Library) Scan() (ScanResult, error) {
	l.scanMu.Lock()
	defer l.scanMu.Unlock()

	forceRebuild := l.needsRebuild()
	if forceRebuild {
		log.Printf("library: build version outdated, rebuilding metadata for all tracks")
	}
	var files []*scanFile
	err := filepath.WalkDir(l.root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if p == l.root {
			return nil
		}
		rel, relErr := filepath.Rel(l.root, p)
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
		base := path.Base(rel)
		sf := &scanFile{
			rel: rel, abs: p, size: info.Size(), mtime: info.ModTime().Unix(),
			ext: ext, origExt: fileExtPreserve(base), base: base,
			nested: strings.Contains(rel, "/"),
		}
		if sf.nested {
			idx := strings.Index(rel, "/")
			sf.top = rel[:idx]
			sf.dir = path.Dir(rel)
		}
		files = append(files, sf)
		return nil
	})
	if err != nil {
		return ScanResult{}, err
	}

	l.mu.RLock()
	oldTracks := l.tracks
	oldRels := l.rels
	overrides := make(map[string]overrideRow, len(l.overrides))
	for k, v := range l.overrides {
		overrides[k] = v
	}
	folders := make(map[string]folderInfo, len(l.folders))
	for k, v := range l.folders {
		folders[k] = v
	}
	l.mu.RUnlock()

	byTop := map[string][]*scanFile{}
	for _, f := range files {
		if f.nested {
			byTop[f.top] = append(byTop[f.top], f)
		}
	}

	works := make([]*scanWork, 0, len(files))
	neededTops := map[string]bool{}
	for _, f := range files {
		w := &scanWork{f: f, oldRel: f.rel}
		id := trackID(f.rel)
		if !forceRebuild {
			if old, ok := oldTracks[id]; ok && oldRels[id] == f.rel && old.Size == f.size && old.Mtime == f.mtime {
				ov, hasOv := overrides[f.rel]
				needOverride := hasOv && ov.Size == f.size && ov.Mtime == f.mtime &&
					((ov.Title != "" && ov.Title != old.Title) || (ov.Artist != "" && ov.Artist != old.Artist))
				if !needOverride {
					w.reusable = true
					w.old = old
				}
			}
		}
		if !w.reusable {
			if ov, ok := overrides[f.rel]; ok && ov.Size == f.size && ov.Mtime == f.mtime {
				ovCopy := ov
				w.ov = &ovCopy
			}
			if f.nested {
				neededTops[f.top] = true
			}
		}
		works = append(works, w)
	}

	tagCache := map[string]embeddedTags{}
	getTags := func(f *scanFile) embeddedTags {
		if tg, ok := tagCache[f.rel]; ok {
			return tg
		}
		tg := readAllTags(f.abs)
		tagCache[f.rel] = tg
		return tg
	}

	newFolders := map[string]folderInfo{}
	for top := range neededTops {
		if _, ok := folders[top]; ok && !forceRebuild {
			continue
		}
		list := byTop[top]
		rs := make([]folderTrack, 0, len(list))
		for _, f := range list {
			tg := getTags(f)
			rs = append(rs, folderTrack{base: f.base, tagTitle: tg.Title, tagArtist: tg.Artist})
		}
		metaArtist := ""
		if m := l.folderMetaByTop(top); m != nil {
			metaArtist = m.RawArtist
		}
		fi := computeFolderInfo(rs, metaArtist)
		folders[top] = fi
		newFolders[top] = fi
	}

	for _, w := range works {
		if w.reusable {
			continue
		}
		w.tags = getTags(w.f)
		var meta *ExcelMeta
		var fin *folderInfo
		if w.f.nested {
			meta = l.folderMetaByTop(w.f.top)
			fi := folders[w.f.top]
			fin = &fi
		} else {
			meta = l.fileMetaByRel(w.f.rel)
		}
		w.title, w.artist, w.src = resolveMeta(w.f.rel, w.f.base, w.tags, meta, fin, w.ov)
	}

	// Canonical names are always written in "歌名 - 歌手" order, so once a
	// folder's files are re-resolved its stored orientation must reflect that.
	// Otherwise the next rebuild would parse the canonical names as
	// "歌手 - 歌名" and rename them back (also swapping title/artist).
	for _, w := range works {
		if w.reusable || !w.f.nested {
			continue
		}
		if fi, ok := folders[w.f.top]; ok {
			fi.Orient = "right"
			folders[w.f.top] = fi
			newFolders[w.f.top] = fi
		}
	}

	items := make([]nameItem, len(works))
	for i, w := range works {
		it := nameItem{oldRel: w.f.rel, dir: w.f.dir, ext: w.f.origExt}
		if w.reusable {
			it.desiredStem = relStemNoExt(w.f.base, w.f.origExt)
			it.locked = true
		} else {
			it.desiredStem = canonicalFileStem(w.f.rel, w.title, w.artist)
		}
		items[i] = it
	}
	finalRels := resolveCollisionNames(items)

	// Two-phase rename (via hidden temp names) avoids overwriting files whose
	// old name equals another file's new canonical name.
	renames := map[string]string{}
	type moveOp struct {
		w     *scanWork
		temp  string
		final string
	}
	var moves []*moveOp
	for i, w := range works {
		if w.reusable {
			w.finalRel = w.f.rel
			continue
		}
		finalRel := finalRels[i]
		if finalRel == w.f.rel {
			w.finalRel = finalRel
			continue
		}
		dir, _ := splitRelDirBase(w.f.rel)
		sum := sha1.Sum([]byte(w.f.rel))
		tempBase := ".renaming-" + strconv.Itoa(i) + "-" + hex.EncodeToString(sum[:4])
		tempRel := tempBase
		if dir != "" {
			tempRel = dir + "/" + tempBase
		}
		absOld := filepath.Join(l.root, filepath.FromSlash(w.f.rel))
		absTemp := filepath.Join(l.root, filepath.FromSlash(tempRel))
		for n := 1; ; n++ {
			if _, err := os.Stat(absTemp); os.IsNotExist(err) {
				break
			}
			tempBase = ".renaming-" + strconv.Itoa(i) + "-" + hex.EncodeToString(sum[:4]) + "-" + strconv.Itoa(n)
			tempRel = tempBase
			if dir != "" {
				tempRel = dir + "/" + tempBase
			}
			absTemp = filepath.Join(l.root, filepath.FromSlash(tempRel))
		}
		if err := os.Rename(absOld, absTemp); err != nil {
			log.Printf("library: rename stage1 failed %s: %v", w.f.rel, err)
			w.finalRel = w.f.rel
			continue
		}
		w.finalRel = finalRel
		moves = append(moves, &moveOp{w: w, temp: tempRel, final: finalRel})
	}
	for _, mv := range moves {
		absTemp := filepath.Join(l.root, filepath.FromSlash(mv.temp))
		absNew := filepath.Join(l.root, filepath.FromSlash(mv.final))
		if _, statErr := os.Stat(absNew); statErr == nil {
			mv.final = freeRelForExisting(l.root, mv.final, mv.w.f.origExt)
			mv.w.finalRel = mv.final
			absNew = filepath.Join(l.root, filepath.FromSlash(mv.final))
		}
		if err := os.Rename(absTemp, absNew); err != nil {
			log.Printf("library: rename stage2 failed %s -> %s: %v", mv.w.f.rel, mv.final, err)
			absOld := filepath.Join(l.root, filepath.FromSlash(mv.w.f.rel))
			if err2 := os.Rename(absTemp, absOld); err2 != nil {
				log.Printf("library: rename rollback failed %s -> %s: %v", mv.temp, mv.w.f.rel, err2)
			}
			mv.w.finalRel = mv.w.f.rel
			continue
		}
		renames[mv.w.f.rel] = mv.final
	}

	var res ScanResult
	newTracks := make(map[string]model.Track, len(works))
	newRels := make(map[string]string, len(works))
	renameID := map[string]string{}
	for _, w := range works {
		if w.reusable {
			id := trackID(w.f.rel)
			newTracks[id] = w.old
			newRels[id] = w.f.rel
			continue
		}
		finalRel := w.finalRel
		id := trackID(finalRel)
		var meta *ExcelMeta
		if w.f.nested {
			meta = l.folderMetaByTop(w.f.top)
		} else {
			meta = l.fileMetaByRel(finalRel)
		}
		oldID := trackID(w.oldRel)
		t := l.assembleTrack(id, finalRel, w.title, w.artist, w.tags, meta, w.f.size, w.f.mtime, oldID)
		newTracks[id] = t
		newRels[id] = finalRel
		if oldID != id {
			renameID[oldID] = id
		}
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

	finalRelMeta := make(map[string][2]int64, len(works))
	for _, w := range works {
		finalRelMeta[w.finalRel] = [2]int64{w.f.size, w.f.mtime}
	}
	finalRelSet := make(map[string]bool, len(works))
	for _, w := range works {
		finalRelSet[w.finalRel] = true
	}
	newOverrides := make(map[string]overrideRow, len(overrides))
	for rel, ov := range overrides {
		nr := rel
		if r, ok := renames[rel]; ok {
			nr = r
		}
		if !finalRelSet[nr] {
			continue
		}
		sm, ok := finalRelMeta[nr]
		if !ok || sm[0] != ov.Size || sm[1] != ov.Mtime {
			continue
		}
		ov.RelPath = nr
		newOverrides[nr] = ov
	}

	if err := l.persist(res, newRels, renameID, newOverrides, newFolders); err != nil {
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
	l.overrides = newOverrides
	l.folders = folders
	l.mu.Unlock()
	if !res.Empty() {
		l.version.Add(1)
	}
	return res, nil
}

func freeRelForExisting(root, rel, ext string) string {
	dir, base := splitRelDirBase(rel)
	stem := relStemNoExt(base, ext)
	for n := 2; ; n++ {
		candStem := fmt.Sprintf("%s (%d)", stem, n)
		candRel := candStem + ext
		if dir != "" {
			candRel = dir + "/" + candRel
		}
		if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(candRel))); os.IsNotExist(err) {
			return candRel
		}
	}
}

func (l *Library) fileMetaByRel(rel string) *ExcelMeta {
	if rid := filenameRID(rel); rid != "" {
		if m, ok := l.meta[rid]; ok {
			return &m
		}
	}
	return nil
}

func (l *Library) folderMetaByTop(top string) *ExcelMeta {
	m := leadingDigitsRe.FindStringSubmatch(top)
	if m == nil {
		return nil
	}
	if em, ok := l.meta[m[1]]; ok {
		return &em
	}
	return nil
}

func trackChanged(a, b model.Track) bool {
	return a.Title != b.Title || a.Artist != b.Artist || a.Album != b.Album ||
		a.RID != b.RID || a.Size != b.Size || a.Mtime != b.Mtime || a.Ext != b.Ext ||
		a.Lang != b.Lang || a.Category != b.Category || a.Composer != b.Composer ||
		a.Genre != b.Genre || a.Year != b.Year || a.Duration != b.Duration ||
		!reflect.DeepEqual(a.Artists, b.Artists) || !reflect.DeepEqual(a.Tags, b.Tags)
}

func (l *Library) assembleTrack(id, rel, title, artist string, tg embeddedTags, meta *ExcelMeta, size, mtime int64, lyricsID string) model.Track {
	nested := strings.Contains(rel, "/")
	rid := ""
	if nested {
		rid = folderRID(rel)
	} else {
		rid = filenameRID(rel)
	}
	siteLang, category := "", ""
	if meta != nil {
		siteLang = meta.Lang
		category = meta.Category
	}
	siteLang = normalizeLang(siteLang)
	category = strings.TrimSpace(category)
	lyricsStatus, lyricsLines := l.lyricsHint(lyricsID)
	lang := resolveTrackLang(siteLang, title, artist, tg.Album, tg.Genre, category, lyricsStatus, lyricsLines)
	category = remapLangCategory(category, lang)
	tags := deriveTags(title, artist, tg.Album, tg.Genre, category, lang, rel)
	ext := strings.ToLower(strings.TrimPrefix(filepath.Ext(rel), "."))
	return model.Track{
		ID: id, RID: rid, Title: title, Artist: artist, Album: tg.Album,
		Ext: ext, Size: size, Mtime: mtime,
		Lang: lang, Category: category, Artists: splitArtists(artist),
		Composer: tg.Composer, Genre: tg.Genre, Year: tg.Year, Tags: tags,
	}
}

// buildTrack resolves a single track in isolation. It is used by unit tests;
// Scan resolves tracks with folder-level context instead.
func (l *Library) buildTrack(id, rel, abs, ext string, size, mtime int64) model.Track {
	tg := readAllTags(abs)
	nested := strings.Contains(rel, "/")
	var meta *ExcelMeta
	var fin *folderInfo
	if nested {
		top := rel
		if i := strings.Index(rel, "/"); i >= 0 {
			top = rel[:i]
		}
		meta = l.folderMetaByTop(top)
		if fi, ok := l.folders[top]; ok {
			fiCopy := fi
			fin = &fiCopy
		} else {
			fi := folderInfo{Orient: "right", SingleSong: true, UniformBad: map[string]bool{}}
			if meta != nil {
				fi.MetaArtist = meta.RawArtist
			}
			fin = &fi
		}
	} else {
		meta = l.fileMetaByRel(rel)
	}
	title, artist, _ := resolveMeta(rel, path.Base(rel), tg, meta, fin, nil)
	return l.assembleTrack(id, rel, title, artist, tg, meta, size, mtime, id)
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

// SetTrackUpdateHook registers the callback used to push single-track derived
// metadata changes (e.g. after lyrics were fetched) to the catalog sync.
func (l *Library) SetTrackUpdateHook(fn func(model.Track)) {
	l.mu.Lock()
	l.onTrackUpdate = fn
	l.mu.Unlock()
}

// RefreshDerived recomputes lang/category/tags for one track from its current
// metadata + lyrics and persists the result. Scan only rebuilds tracks whose
// file changed (or when trackBuildVersion is bumped), so without this a lyrics
// record fetched after the scan would never affect the track's language.
// It returns the (possibly updated) track and whether anything changed.
func (l *Library) RefreshDerived(id string) (model.Track, bool) {
	l.mu.RLock()
	track, ok := l.tracks[id]
	rel := l.rels[id]
	hook := l.onTrackUpdate
	l.mu.RUnlock()
	if !ok || rel == "" {
		return model.Track{}, false
	}

	var meta *ExcelMeta
	if strings.Contains(rel, "/") {
		meta = l.folderMetaByTop(rel[:strings.Index(rel, "/")])
	} else {
		meta = l.fileMetaByRel(rel)
	}
	siteLang, category := "", ""
	if meta != nil {
		siteLang = normalizeLang(meta.Lang)
		category = strings.TrimSpace(meta.Category)
	}
	lyricsStatus, lyricsLines := l.lyricsHint(id)
	lang := resolveTrackLang(siteLang, track.Title, track.Artist, track.Album, track.Genre, category, lyricsStatus, lyricsLines)
	category = remapLangCategory(category, lang)
	tags := deriveTags(track.Title, track.Artist, track.Album, track.Genre, category, lang, rel)
	if lang == track.Lang && category == track.Category && reflect.DeepEqual(tags, track.Tags) {
		return track, false
	}

	updated := track
	updated.Lang = lang
	updated.Category = category
	updated.Tags = tags
	if l.db != nil {
		if _, err := l.db.Exec(`UPDATE tracks SET lang = ?, category = ?, tags = ? WHERE id = ?`,
			lang, category, marshalStrings(tags), id); err != nil {
			log.Printf("library: refresh derived %s: %v", id, err)
			return track, false
		}
	}
	l.mu.Lock()
	l.tracks[id] = updated
	l.mu.Unlock()
	l.version.Add(1)
	if hook != nil {
		hook(updated)
	}
	return updated, true
}

func (l *Library) persist(res ScanResult, newRels map[string]string, renameID map[string]string, overrides map[string]overrideRow, newFolders map[string]folderInfo) error {
	if l.db == nil {
		return nil
	}
	if res.Empty() && len(newFolders) == 0 {
		return nil
	}
	tx, err := l.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()

	for top, fi := range newFolders {
		badKeys := make([]string, 0, len(fi.UniformBad))
		for k := range fi.UniformBad {
			badKeys = append(badKeys, k)
		}
		single := 0
		if fi.SingleSong {
			single = 1
		}
		if _, err := tx.Exec(`INSERT INTO folder_meta (top, orient, single_song, uniform_bad, meta_artist, updated_at)
			VALUES (?, ?, ?, ?, ?, strftime('%s','now'))
			ON CONFLICT(top) DO UPDATE SET orient=excluded.orient, single_song=excluded.single_song,
				uniform_bad=excluded.uniform_bad, meta_artist=excluded.meta_artist, updated_at=excluded.updated_at`,
			top, fi.Orient, single, marshalStrings(badKeys), fi.MetaArtist); err != nil {
			return err
		}
	}

	if _, err := tx.Exec(`DELETE FROM track_overrides`); err != nil {
		return err
	}
	if len(overrides) > 0 {
		stmt, err := tx.Prepare(`INSERT INTO track_overrides (rel_path, title, artist, source, size, mtime, updated_at)
			VALUES (?, ?, ?, ?, ?, ?, ?)`)
		if err != nil {
			return err
		}
		for _, ov := range overrides {
			if _, err := stmt.Exec(ov.RelPath, ov.Title, ov.Artist, ov.Source, ov.Size, ov.Mtime, ov.UpdatedAt); err != nil {
				stmt.Close()
				return err
			}
		}
		stmt.Close()
	}

	for _, id := range res.Removed {
		if newID, ok := renameID[id]; ok {
			if _, err := tx.Exec(`UPDATE OR REPLACE lyrics SET track_id = ? WHERE track_id = ?`, newID, id); err != nil {
				return err
			}
		} else {
			if _, err := tx.Exec(`DELETE FROM lyrics WHERE track_id = ?`, id); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(`DELETE FROM tracks WHERE id = ?`, id); err != nil {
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
