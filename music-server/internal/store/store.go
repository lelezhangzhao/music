package store

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/mozillazg/go-pinyin"
	_ "modernc.org/sqlite"
)

type Track struct {
	ID       string   `json:"id"`
	RID      string   `json:"rid,omitempty"`
	Title    string   `json:"title"`
	Artist   string   `json:"artist"`
	Album    string   `json:"album,omitempty"`
	Ext      string   `json:"ext"`
	Size     int64    `json:"size"`
	Mtime    int64    `json:"mtime"`
	Duration float64  `json:"duration,omitempty"`
	Lang     string   `json:"lang,omitempty"`
	Category string   `json:"category,omitempty"`
	Artists  []string `json:"artists,omitempty"`
	Composer string   `json:"composer,omitempty"`
	Genre    string   `json:"genre,omitempty"`
	Year     int      `json:"year,omitempty"`
	Tags     []string `json:"tags,omitempty"`
	UserTags []string `json:"user_tags,omitempty"`
}

type ArtistCount struct {
	Artist  string `json:"artist"`
	Count   int    `json:"count"`
	Initial string `json:"initial,omitempty"`
}

type FacetItem struct {
	Value string `json:"value"`
	Label string `json:"label,omitempty"`
	Count int    `json:"count"`
}

type Facets struct {
	Categories []FacetItem `json:"categories"`
	Langs      []FacetItem `json:"langs"`
	Exts       []FacetItem `json:"exts"`
	Tags       []FacetItem `json:"tags"`
	UserTags   []FacetItem `json:"user_tags"`
	Genres     []FacetItem `json:"genres"`
	Decades    []FacetItem `json:"decades"`
	Albums     []FacetItem `json:"albums"`
	Total      int         `json:"total"`
}

// Filter carries all supported track list/facet query conditions.
// Within one dimension multiple values are OR-ed; different dimensions are AND-ed.
type Filter struct {
	Q          string
	IDs        []string
	Artists    []string
	Categories []string
	Langs      []string
	Exts       []string
	Tags       []string
	Genres     []string
	Albums     []string
	Decades    []int
	Sort       string
	UserID     string
	Limit      int
	Offset     int
}

type Store struct {
	db *sql.DB

	facetsMu    sync.Mutex
	facetsCache map[string]facetsCacheEntry
	facetsGen   uint64
}

const (
	// facetsCacheTTL 控制 Facets 查询结果缓存的存活时间，
	// 数据同步与用户标签写操作会主动失效缓存。
	facetsCacheTTL        = 5 * time.Second
	facetsCacheMaxEntries = 128
)

type facetsCacheEntry struct {
	facets    Facets
	expiresAt time.Time
}

func Open(path string) (*Store, error) {
	if path != ":memory:" {
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return nil, fmt.Errorf("mkdir db dir: %w", err)
		}
	}
	dsn := path
	if path != ":memory:" {
		dsn = fmt.Sprintf("file:%s?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)", path)
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	// Single writer keeps catalog updates deterministic and avoids SQLITE_BUSY.
	db.SetMaxOpenConns(1)
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, fmt.Errorf("init schema: %w", err)
	}
	if err := ensureTrackColumns(db); err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate schema: %w", err)
	}
	if err := ensureFavoriteColumns(db); err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate favorites schema: %w", err)
	}
	if _, err := db.Exec(indexes); err != nil {
		db.Close()
		return nil, fmt.Errorf("init indexes: %w", err)
	}
	return &Store{db: db}, nil
}

func (s *Store) Close() error { return s.db.Close() }

const schema = `
CREATE TABLE IF NOT EXISTS tracks (
	agent_id TEXT NOT NULL,
	id TEXT NOT NULL,
	rid TEXT,
	title TEXT NOT NULL DEFAULT '',
	artist TEXT NOT NULL DEFAULT '',
	album TEXT NOT NULL DEFAULT '',
	ext TEXT NOT NULL DEFAULT '',
	size INTEGER NOT NULL DEFAULT 0,
	mtime INTEGER NOT NULL DEFAULT 0,
	duration REAL NOT NULL DEFAULT 0,
	lang TEXT NOT NULL DEFAULT '',
	category TEXT NOT NULL DEFAULT '',
	composer TEXT NOT NULL DEFAULT '',
	genre TEXT NOT NULL DEFAULT '',
	year INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (agent_id, id)
);
CREATE TABLE IF NOT EXISTS track_artists (
	agent_id TEXT NOT NULL,
	track_id TEXT NOT NULL,
	name TEXT NOT NULL,
	initial TEXT NOT NULL DEFAULT '#',
	PRIMARY KEY (agent_id, track_id, name)
);
CREATE TABLE IF NOT EXISTS track_tags (
	agent_id TEXT NOT NULL,
	track_id TEXT NOT NULL,
	tag TEXT NOT NULL,
	PRIMARY KEY (agent_id, track_id, tag)
);
CREATE TABLE IF NOT EXISTS user_tags (
	user_id TEXT NOT NULL,
	agent_id TEXT NOT NULL,
	track_id TEXT NOT NULL,
	tag TEXT NOT NULL,
	created_at INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (user_id, agent_id, track_id, tag)
);
CREATE TABLE IF NOT EXISTS user_favorites (
	user_id TEXT NOT NULL,
	agent_id TEXT NOT NULL,
	track_id TEXT NOT NULL,
	track_json TEXT NOT NULL DEFAULT '',
	created_at INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (user_id, agent_id, track_id)
);
CREATE TABLE IF NOT EXISTS dev_tasks (
	id TEXT PRIMARY KEY,
	user TEXT NOT NULL,
	status TEXT NOT NULL DEFAULT 'queued',
	messages TEXT NOT NULL DEFAULT '[]',
	image TEXT,
	question TEXT,
	answer TEXT,
	question_ids TEXT NOT NULL DEFAULT '[]',
	lease_hash TEXT NOT NULL DEFAULT '',
	expires INTEGER NOT NULL DEFAULT 0,
	queued_at INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS dev_builds (
	id TEXT PRIMARY KEY,
	task_id TEXT NOT NULL,
	sha256 TEXT NOT NULL,
	size INTEGER NOT NULL DEFAULT 0,
	created_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_dev_tasks_user ON dev_tasks(user, queued_at);
CREATE INDEX IF NOT EXISTS idx_dev_builds_task ON dev_builds(task_id, created_at);`

const indexes = `
CREATE INDEX IF NOT EXISTS idx_tracks_title ON tracks(agent_id, title);
CREATE INDEX IF NOT EXISTS idx_tracks_artist ON tracks(agent_id, artist);
CREATE INDEX IF NOT EXISTS idx_tracks_category ON tracks(agent_id, category);
CREATE INDEX IF NOT EXISTS idx_tracks_lang ON tracks(agent_id, lang);
CREATE INDEX IF NOT EXISTS idx_tracks_ext ON tracks(agent_id, ext);
CREATE INDEX IF NOT EXISTS idx_track_artists_name ON track_artists(agent_id, name);
CREATE INDEX IF NOT EXISTS idx_track_artists_initial ON track_artists(agent_id, initial);
CREATE INDEX IF NOT EXISTS idx_track_tags_tag ON track_tags(agent_id, tag);
CREATE INDEX IF NOT EXISTS idx_user_tags_tag ON user_tags(user_id, agent_id, tag);
CREATE INDEX IF NOT EXISTS idx_user_favorites_user ON user_favorites(user_id, agent_id, created_at);`

func ensureTrackColumns(db *sql.DB) error {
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
		{"composer", "TEXT NOT NULL DEFAULT ''"},
		{"genre", "TEXT NOT NULL DEFAULT ''"},
		{"year", "INTEGER NOT NULL DEFAULT 0"},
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

func ensureFavoriteColumns(db *sql.DB) error {
	rows, err := db.Query(`PRAGMA table_info(user_favorites)`)
	if err != nil {
		return err
	}
	hasTrackJSON := false
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			rows.Close()
			return err
		}
		if name == "track_json" {
			hasTrackJSON = true
		}
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if hasTrackJSON {
		return nil
	}
	_, err = db.Exec(`ALTER TABLE user_favorites ADD COLUMN track_json TEXT NOT NULL DEFAULT ''`)
	return err
}

// InitialOf computes the A-Z index letter for an artist name.
func InitialOf(name string) string {
	name = strings.TrimSpace(name)
	if name == "" {
		return "#"
	}
	r := []rune(name)[0]
	switch {
	case r >= 'a' && r <= 'z':
		return string(r - 'a' + 'A')
	case r >= 'A' && r <= 'Z':
		return string(r)
	case r < 128:
		return "#"
	}
	py := pinyin.Pinyin(string(r), pinyin.NewArgs())
	if len(py) > 0 && len(py[0]) > 0 && py[0][0] != "" {
		c := []rune(py[0][0])[0]
		if c >= 'a' && c <= 'z' {
			return string(c - 'a' + 'A')
		}
		if c >= 'A' && c <= 'Z' {
			return string(c)
		}
	}
	return "#"
}

func (s *Store) Sync(agentID string, version int64, reset bool, tracks []Track, removed []string) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()

	if err := applySync(tx, agentID, reset, tracks, removed); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	s.invalidateFacetsCache()
	_ = version // version is tracked in the hub; kept in the API signature for future audit tables
	return nil
}

func applySync(tx *sql.Tx, agentID string, reset bool, tracks []Track, removed []string) error {
	if reset {
		if _, err := tx.Exec(`DELETE FROM user_tags WHERE agent_id = ?`, agentID); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM track_tags WHERE agent_id = ?`, agentID); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM track_artists WHERE agent_id = ?`, agentID); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM tracks WHERE agent_id = ?`, agentID); err != nil {
			return err
		}
	}
	if len(tracks) > 0 {
		upsert, err := tx.Prepare(`INSERT INTO tracks
			(agent_id, id, rid, title, artist, album, ext, size, mtime, duration,
			 lang, category, composer, genre, year)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(agent_id, id) DO UPDATE SET
				rid=excluded.rid, title=excluded.title, artist=excluded.artist, album=excluded.album,
				ext=excluded.ext, size=excluded.size, mtime=excluded.mtime, duration=excluded.duration,
				lang=excluded.lang, category=excluded.category, composer=excluded.composer,
				genre=excluded.genre, year=excluded.year`)
		if err != nil {
			return err
		}
		defer upsert.Close()
		delArtists, err := tx.Prepare(`DELETE FROM track_artists WHERE agent_id = ? AND track_id = ?`)
		if err != nil {
			return err
		}
		defer delArtists.Close()
		insArtist, err := tx.Prepare(`INSERT OR IGNORE INTO track_artists (agent_id, track_id, name, initial) VALUES (?, ?, ?, ?)`)
		if err != nil {
			return err
		}
		defer insArtist.Close()
		delTags, err := tx.Prepare(`DELETE FROM track_tags WHERE agent_id = ? AND track_id = ?`)
		if err != nil {
			return err
		}
		defer delTags.Close()
		insTag, err := tx.Prepare(`INSERT OR IGNORE INTO track_tags (agent_id, track_id, tag) VALUES (?, ?, ?)`)
		if err != nil {
			return err
		}
		defer insTag.Close()

		for _, t := range tracks {
			if strings.TrimSpace(t.ID) == "" {
				continue
			}
			if _, err := upsert.Exec(agentID, t.ID, t.RID, t.Title, t.Artist, t.Album, t.Ext,
				t.Size, t.Mtime, t.Duration, deriveLang(t.Lang, t.Category), t.Category, t.Composer, t.Genre, t.Year); err != nil {
				return err
			}
			if _, err := delArtists.Exec(agentID, t.ID); err != nil {
				return err
			}
			for _, name := range t.Artists {
				name = strings.TrimSpace(name)
				if name == "" {
					continue
				}
				if _, err := insArtist.Exec(agentID, t.ID, name, InitialOf(name)); err != nil {
					return err
				}
			}
			if _, err := delTags.Exec(agentID, t.ID); err != nil {
				return err
			}
			for _, tag := range t.Tags {
				tag = normalizeTag(tag)
				if tag == "" {
					continue
				}
				if _, err := insTag.Exec(agentID, t.ID, tag); err != nil {
					return err
				}
			}
		}
	}
	for _, id := range removed {
		if id == "" {
			continue
		}
		if _, err := tx.Exec(`DELETE FROM user_tags WHERE agent_id = ? AND track_id = ?`, agentID, id); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM track_tags WHERE agent_id = ? AND track_id = ?`, agentID, id); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM track_artists WHERE agent_id = ? AND track_id = ?`, agentID, id); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM tracks WHERE agent_id = ? AND id = ?`, agentID, id); err != nil {
			return err
		}
	}
	return nil
}

func escapeLike(v string) string {
	v = strings.ReplaceAll(v, `\`, `\\`)
	v = strings.ReplaceAll(v, `%`, `\%`)
	v = strings.ReplaceAll(v, `_`, `\_`)
	return v
}

// 语种标签归一化。
//
// 曲目的 lang 由 music-agent 判定并写入；服务端不做语种判定，也不改写别的
// 语种桶，只把「同一语种的不同写法」（历史数据 / 其它数据源写入的「中文」
// 「國語」「Mandarin」等）折叠到统一桶名，避免：
//  1. APP 以 lang=华语 筛选时漏掉写成「中文」「国语」的华语歌；
//  2. 语种分面里同时出现「华语」「中文」两个重复入口，计数被拆散。
//
// 「轻音乐」是「纯音乐」下的细分桶：music-agent 把轻音乐曲目的语种仍写成
// 「纯音乐」，只在 track_tags 上额外打「轻音乐」标签。服务端在筛选/分面层
// 把「轻音乐」作为子桶桥接（见 langWhereClause / addLightMusicFacet），
// 二者不合并成同一个桶名；历史数据里直接写 lang=轻音乐 的行仍然保留。
var langAliases = map[string]string{
	"华语": "华语", "華語": "华语", "中文": "华语", "中文歌": "华语", "中文歌曲": "华语",
	"国语": "华语", "國語": "华语", "汉语": "华语", "漢語": "华语",
	"普通话": "华语", "普通話": "华语", "mandarin": "华语", "chinese": "华语",
	"粤语": "粤语", "粵語": "粤语", "粤語": "粤语", "广东话": "粤语", "廣東話": "粤语",
	"cantonese": "粤语",
	"英语":        "英语", "英語": "英语", "英文": "英语", "english": "英语",
	"日语": "日语", "日語": "日语", "日文": "日语", "japanese": "日语",
	"韩语": "韩语", "韓語": "韩语", "韩文": "韩语", "korean": "韩语",
	"纯音乐": "纯音乐", "純音樂": "纯音乐",
	"轻音乐": "轻音乐", "輕音樂": "轻音乐",
}

// langBuckets 是可以从 category 回退推导的语种桶名（见 deriveLang）。
// 不含「欧美」「日韩」「无损专区」「车载DJ」等编辑分类：它们无法唯一确定语种。
var langBuckets = map[string]bool{
	"华语": true, "粤语": true, "英语": true, "日语": true, "韩语": true,
	"纯音乐": true, "轻音乐": true,
}

// langAliasExpansion 保存每个语种桶对应的全部写法（含桶名本身），用于筛选时
// 兼容库中尚未被归一化的旧数据。
var langAliasExpansion = func() map[string][]string {
	out := map[string][]string{}
	for alias, canonical := range langAliases {
		out[canonical] = append(out[canonical], alias)
	}
	for k := range out {
		sort.Strings(out[k])
	}
	return out
}()

// NormalizeLang 把语种标签的各种写法折叠到统一桶名；未知取值原样返回
// （仅去首尾空白、去除内部空白），不猜测语种。
func NormalizeLang(raw string) string {
	t := strings.TrimSpace(raw)
	if t == "" {
		return ""
	}
	if fields := strings.Fields(t); len(fields) > 1 {
		t = strings.Join(fields, "")
	}
	if canonical, ok := langAliases[t]; ok {
		return canonical
	}
	if canonical, ok := langAliases[strings.ToLower(t)]; ok {
		return canonical
	}
	return t
}

// deriveLang 计算同步入库时保存的 lang：优先使用 agent 给出的语种（归一化后），
// 仅当 agent 未给出语种、且 category 本身就是语种桶（如「华语」「粤语」「轻音乐」）
// 时回退到 category，避免这些曲目在语种分面与 lang 筛选里彻底消失。
func deriveLang(lang, category string) string {
	if v := NormalizeLang(lang); v != "" {
		return v
	}
	if v := NormalizeLang(category); langBuckets[v] {
		return v
	}
	return ""
}

// langQueryValues 把筛选请求里的语种取值展开成「桶名 + 全部同义写法」，
// 使 lang=华语 也能命中库里尚未归一化的「中文」「国语」等旧数据。
func langQueryValues(langs []string) []string {
	seen := make(map[string]bool, len(langs)*2)
	out := make([]string, 0, len(langs)*2)
	add := func(v string) {
		v = strings.TrimSpace(v)
		if v == "" || seen[v] {
			return
		}
		seen[v] = true
		out = append(out, v)
	}
	for _, raw := range langs {
		canonical := NormalizeLang(raw)
		add(canonical)
		for _, alias := range langAliasExpansion[canonical] {
			add(alias)
		}
	}
	return out
}

// 语种维度上的「轻音乐」子桶与「纯音乐」父桶。
const (
	pureMusicLang  = "纯音乐"
	lightMusicLang = "轻音乐"
	// lightMusicTag 是 music-agent 打在轻音乐曲目上的细分标签（语种仍写纯音乐）。
	lightMusicTag = "轻音乐"
)

// langWhereClause 生成语种维度的 WHERE 条件：
//
//  1. 入参按同义写法归一后展开成「桶名 + 全部别名」，精确匹配 t.lang（非 LIKE），
//     不会把其它语种的曲目带出来；
//  2. 「轻音乐」是「纯音乐」的子桶：按「纯音乐」筛选时一并带出轻音乐；
//     按「轻音乐」筛选时命中 lang=轻音乐 的历史行，或 lang=纯音乐 且带
//     「轻音乐」派生标签（track_tags）的曲目——music-agent 的语种仍写纯音乐；
//  3. 只认 agent 派生的 track_tags，不把用户自建的 user_tags 当作语种证据。
//
// 无有效取值时返回空条件（调用方跳过拼接）。
func langWhereClause(langs []string) (string, []any) {
	requested := make(map[string]bool, len(langs)+2)
	for _, raw := range langs {
		if b := NormalizeLang(raw); b != "" {
			requested[b] = true
		}
	}
	if len(requested) == 0 {
		return "", nil
	}
	pureRequested := requested[pureMusicLang]
	if pureRequested {
		// 轻音乐 ⊆ 纯音乐：按纯音乐筛选时一并带出轻音乐桶。
		requested[lightMusicLang] = true
	}
	buckets := make([]string, 0, len(requested))
	for b := range requested {
		buckets = append(buckets, b)
	}
	values := langQueryValues(buckets)
	cond := `t.lang IN (` + placeholders(len(values)) + `)`
	args := anyArgs(values)
	if requested[lightMusicLang] && !pureRequested {
		// 请求只含轻音乐：还要命中「纯音乐 + 轻音乐派生标签」的曲目。
		pureValues := langQueryValues([]string{pureMusicLang})
		cond = `(t.lang IN (` + placeholders(len(values)) + `) OR (t.lang IN (` + placeholders(len(pureValues)) + `)
			AND EXISTS (SELECT 1 FROM track_tags lt WHERE lt.agent_id=t.agent_id AND lt.track_id=t.id AND lt.tag=?)))`
		args = append(args, anyArgs(pureValues)...)
		args = append(args, lightMusicTag)
	}
	return cond, args
}

func placeholders(n int) string {
	if n <= 0 {
		return ""
	}
	return strings.Repeat("?,", n-1) + "?"
}

func anyArgs(values []string) []any {
	out := make([]any, len(values))
	for i, v := range values {
		out[i] = v
	}
	return out
}

func buildWhere(agentID string, f Filter, exclude string) (string, []any) {
	conds := []string{"t.agent_id = ?"}
	args := []any{agentID}
	if q := strings.TrimSpace(f.Q); q != "" {
		like := "%" + escapeLike(q) + "%"
		conds = append(conds, `(t.title LIKE ? ESCAPE '\' OR t.artist LIKE ? ESCAPE '\' OR t.album LIKE ? ESCAPE '\' OR t.category LIKE ? ESCAPE '\' OR t.lang LIKE ? ESCAPE '\' OR t.genre LIKE ? ESCAPE '\'
			OR EXISTS (SELECT 1 FROM track_tags tt WHERE tt.agent_id=t.agent_id AND tt.track_id=t.id AND tt.tag LIKE ? ESCAPE '\')
			OR EXISTS (SELECT 1 FROM user_tags ut WHERE ut.user_id=? AND ut.agent_id=t.agent_id AND ut.track_id=t.id AND ut.tag LIKE ? ESCAPE '\'))`)
		args = append(args, like, like, like, like, like, like, like, f.UserID, like)
	}
	if len(f.IDs) > 0 {
		conds = append(conds, `t.id IN (`+placeholders(len(f.IDs))+`)`)
		args = append(args, anyArgs(f.IDs)...)
	}
	if exclude != "artist" && len(f.Artists) > 0 {
		conds = append(conds, `EXISTS (SELECT 1 FROM track_artists ta WHERE ta.agent_id=t.agent_id AND ta.track_id=t.id AND ta.name IN (`+placeholders(len(f.Artists))+`))`)
		args = append(args, anyArgs(f.Artists)...)
	}
	if exclude != "category" && len(f.Categories) > 0 {
		conds = append(conds, `t.category IN (`+placeholders(len(f.Categories))+`)`)
		args = append(args, anyArgs(f.Categories)...)
	}
	if exclude != "lang" && len(f.Langs) > 0 {
		if cond, langArgs := langWhereClause(f.Langs); cond != "" {
			conds = append(conds, cond)
			args = append(args, langArgs...)
		}
	}
	if exclude != "ext" && len(f.Exts) > 0 {
		conds = append(conds, `t.ext IN (`+placeholders(len(f.Exts))+`)`)
		args = append(args, anyArgs(f.Exts)...)
	}
	if exclude != "genre" && len(f.Genres) > 0 {
		conds = append(conds, `t.genre IN (`+placeholders(len(f.Genres))+`)`)
		args = append(args, anyArgs(f.Genres)...)
	}
	if exclude != "album" && len(f.Albums) > 0 {
		conds = append(conds, `t.album IN (`+placeholders(len(f.Albums))+`)`)
		args = append(args, anyArgs(f.Albums)...)
	}
	if exclude != "tag" && len(f.Tags) > 0 {
		ph := placeholders(len(f.Tags))
		conds = append(conds, `(EXISTS (SELECT 1 FROM track_tags tt WHERE tt.agent_id=t.agent_id AND tt.track_id=t.id AND tt.tag IN (`+ph+`))
			OR EXISTS (SELECT 1 FROM user_tags ut WHERE ut.user_id=? AND ut.agent_id=t.agent_id AND ut.track_id=t.id AND ut.tag IN (`+ph+`)))`)
		args = append(args, anyArgs(f.Tags)...)
		args = append(args, f.UserID)
		args = append(args, anyArgs(f.Tags)...)
	}
	if exclude != "decade" && len(f.Decades) > 0 {
		parts := make([]string, 0, len(f.Decades))
		for _, d := range f.Decades {
			parts = append(parts, `(t.year >= ? AND t.year < ?)`)
			args = append(args, d, d+10)
		}
		conds = append(conds, `(`+strings.Join(parts, " OR ")+`)`)
	}
	return strings.Join(conds, " AND "), args
}

// 按歌手排序时把无歌手（空 artist）的曲目统一放到最后，避免大量未标注
// 歌手的电音/串烧等占满默认列表的第一页。
const emptyArtistLastOrder = "(TRIM(COALESCE(t.artist, '')) = ''), t.artist COLLATE NOCASE, t.title COLLATE NOCASE, t.id"

func orderClause(sortKey string) string {
	switch strings.ToLower(strings.TrimSpace(sortKey)) {
	case "title":
		return "t.title COLLATE NOCASE, t.artist COLLATE NOCASE, t.id"
	case "artist":
		return emptyArtistLastOrder
	case "recent":
		return "t.mtime DESC, t.id"
	case "size":
		return "t.size DESC, t.title COLLATE NOCASE, t.id"
	case "format":
		return "t.ext COLLATE NOCASE, t.artist COLLATE NOCASE, t.title COLLATE NOCASE, t.id"
	default:
		return emptyArtistLastOrder
	}
}

func (s *Store) List(agentID string, f Filter) ([]Track, int, error) {
	if f.Limit <= 0 {
		f.Limit = 100
	}
	if f.Limit > 500 {
		f.Limit = 500
	}
	if f.Offset < 0 {
		f.Offset = 0
	}
	cond, args := buildWhere(agentID, f, "")
	var total int
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM tracks t WHERE `+cond, args...).Scan(&total); err != nil {
		return nil, 0, err
	}
	query := `SELECT t.id, COALESCE(t.rid,''), t.title, t.artist, COALESCE(t.album,''), t.ext, t.size, t.mtime,
		t.duration, t.lang, t.category, t.composer, t.genre, t.year
		FROM tracks t WHERE ` + cond + ` ORDER BY ` + orderClause(f.Sort) + ` LIMIT ? OFFSET ?`
	args2 := append(append([]any{}, args...), f.Limit, f.Offset)
	rows, err := s.db.Query(query, args2...)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	out := make([]Track, 0, f.Limit)
	for rows.Next() {
		var t Track
		if err := rows.Scan(&t.ID, &t.RID, &t.Title, &t.Artist, &t.Album, &t.Ext, &t.Size, &t.Mtime,
			&t.Duration, &t.Lang, &t.Category, &t.Composer, &t.Genre, &t.Year); err != nil {
			return nil, 0, err
		}
		out = append(out, t)
	}
	if err := rows.Err(); err != nil {
		return nil, 0, err
	}
	if err := s.attachChildren(agentID, f.UserID, out); err != nil {
		return nil, 0, err
	}
	return out, total, nil
}

func (s *Store) attachChildren(agentID, userID string, tracks []Track) error {
	if len(tracks) == 0 {
		return nil
	}
	index := make(map[string]int, len(tracks))
	ids := make([]string, 0, len(tracks))
	for i := range tracks {
		index[tracks[i].ID] = i
		ids = append(ids, tracks[i].ID)
		tracks[i].Artists = nil
		tracks[i].Tags = nil
		tracks[i].UserTags = nil
	}
	ph := placeholders(len(ids))
	idArgs := anyArgs(ids)

	rows, err := s.db.Query(`SELECT track_id, name FROM track_artists WHERE agent_id = ? AND track_id IN (`+ph+`)`, append([]any{agentID}, idArgs...)...)
	if err != nil {
		return err
	}
	for rows.Next() {
		var id, name string
		if err := rows.Scan(&id, &name); err != nil {
			rows.Close()
			return err
		}
		if i, ok := index[id]; ok {
			tracks[i].Artists = append(tracks[i].Artists, name)
		}
	}
	if err := rows.Close(); err != nil {
		return err
	}

	rows, err = s.db.Query(`SELECT track_id, tag FROM track_tags WHERE agent_id = ? AND track_id IN (`+ph+`)`, append([]any{agentID}, idArgs...)...)
	if err != nil {
		return err
	}
	for rows.Next() {
		var id, tag string
		if err := rows.Scan(&id, &tag); err != nil {
			rows.Close()
			return err
		}
		if i, ok := index[id]; ok {
			tracks[i].Tags = append(tracks[i].Tags, tag)
		}
	}
	if err := rows.Close(); err != nil {
		return err
	}

	if strings.TrimSpace(userID) != "" {
		rows, err = s.db.Query(`SELECT track_id, tag FROM user_tags WHERE user_id = ? AND agent_id = ? AND track_id IN (`+ph+`)`, append([]any{userID, agentID}, idArgs...)...)
		if err != nil {
			return err
		}
		for rows.Next() {
			var id, tag string
			if err := rows.Scan(&id, &tag); err != nil {
				rows.Close()
				return err
			}
			if i, ok := index[id]; ok {
				tracks[i].UserTags = append(tracks[i].UserTags, tag)
			}
		}
		if err := rows.Close(); err != nil {
			return err
		}
	}

	for i := range tracks {
		sort.Strings(tracks[i].Tags)
		sort.Strings(tracks[i].UserTags)
	}
	return nil
}

// RecommendPool 一次性读取某 agent 的全库曲目，并内存装配 Artists / Tags / UserTags。
// userID TrimSpace 后为空时跳过 user_tags 查询（UserTags 保持为空）。
// 返回切片非 nil（空库返回 []Track{}）；子列表均按升序返回。
// 不复用 attachChildren：后者按页内 id 拼 IN 占位符，全库量级会超过 SQLite 变量上限。
func (s *Store) RecommendPool(agentID, userID string) ([]Track, error) {
	rows, err := s.db.Query(`SELECT t.id, COALESCE(t.rid,''), t.title, t.artist, COALESCE(t.album,''), t.ext, t.size, t.mtime,
		t.duration, t.lang, t.category, t.composer, t.genre, t.year
		FROM tracks t WHERE t.agent_id = ? ORDER BY t.id`, agentID)
	if err != nil {
		return nil, err
	}
	tracks := make([]Track, 0, 256)
	index := make(map[string]int)
	for rows.Next() {
		var t Track
		if err := rows.Scan(&t.ID, &t.RID, &t.Title, &t.Artist, &t.Album, &t.Ext, &t.Size, &t.Mtime,
			&t.Duration, &t.Lang, &t.Category, &t.Composer, &t.Genre, &t.Year); err != nil {
			rows.Close()
			return nil, err
		}
		index[t.ID] = len(tracks)
		tracks = append(tracks, t)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	if err := rows.Close(); err != nil {
		return nil, err
	}

	artists, err := s.queryTrackChildPairs(`SELECT track_id, name FROM track_artists WHERE agent_id = ? ORDER BY track_id, name`, agentID)
	if err != nil {
		return nil, err
	}
	for _, pair := range artists {
		if i, ok := index[pair[0]]; ok {
			tracks[i].Artists = append(tracks[i].Artists, pair[1])
		}
	}

	tags, err := s.queryTrackChildPairs(`SELECT track_id, tag FROM track_tags WHERE agent_id = ? ORDER BY track_id, tag`, agentID)
	if err != nil {
		return nil, err
	}
	for _, pair := range tags {
		if i, ok := index[pair[0]]; ok {
			tracks[i].Tags = append(tracks[i].Tags, pair[1])
		}
	}

	if strings.TrimSpace(userID) != "" {
		userTags, err := s.queryTrackChildPairs(`SELECT track_id, tag FROM user_tags WHERE user_id = ? AND agent_id = ? ORDER BY track_id, tag`, userID, agentID)
		if err != nil {
			return nil, err
		}
		for _, pair := range userTags {
			if i, ok := index[pair[0]]; ok {
				tracks[i].UserTags = append(tracks[i].UserTags, pair[1])
			}
		}
	}

	for i := range tracks {
		sort.Strings(tracks[i].Artists)
		sort.Strings(tracks[i].Tags)
		sort.Strings(tracks[i].UserTags)
	}
	return tracks, nil
}

func (s *Store) queryTrackChildPairs(query string, args ...any) ([][2]string, error) {
	rows, err := s.db.Query(query, args...)
	if err != nil {
		return nil, err
	}
	out := make([][2]string, 0, 64)
	for rows.Next() {
		var id, value string
		if err := rows.Scan(&id, &value); err != nil {
			rows.Close()
			return nil, err
		}
		out = append(out, [2]string{id, value})
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	if err := rows.Close(); err != nil {
		return nil, err
	}
	return out, nil
}

func (s *Store) simpleFacets(agentID string, f Filter, dimension, column string, limit int) ([]FacetItem, error) {
	cond, args := buildWhere(agentID, f, dimension)
	query := `SELECT t.` + column + ` AS v, COUNT(*) AS c FROM tracks t
		WHERE ` + cond + ` AND t.` + column + ` <> ''
		GROUP BY t.` + column + `
		ORDER BY c DESC, v COLLATE NOCASE LIMIT ?`
	args = append(args, limit)
	rows, err := s.db.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]FacetItem, 0, 16)
	for rows.Next() {
		var item FacetItem
		if err := rows.Scan(&item.Value, &item.Count); err != nil {
			return nil, err
		}
		out = append(out, item)
	}
	return out, rows.Err()
}

func (s *Store) tagFacets(agentID string, f Filter, limit int) ([]FacetItem, error) {
	cond, args := buildWhere(agentID, f, "tag")
	query := `SELECT x.tag, COUNT(DISTINCT x.track_id) AS c
		FROM (
			SELECT track_id, tag FROM track_tags WHERE agent_id = ?
			UNION
			SELECT track_id, tag FROM user_tags WHERE user_id = ? AND agent_id = ?
		) x
		JOIN tracks t ON t.agent_id = ? AND t.id = x.track_id
		WHERE ` + cond + `
		GROUP BY x.tag
		ORDER BY c DESC, x.tag COLLATE NOCASE LIMIT ?`
	qargs := []any{agentID, f.UserID, agentID, agentID}
	qargs = append(qargs, args...)
	qargs = append(qargs, limit)
	rows, err := s.db.Query(query, qargs...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]FacetItem, 0, 16)
	for rows.Next() {
		var item FacetItem
		if err := rows.Scan(&item.Value, &item.Count); err != nil {
			return nil, err
		}
		out = append(out, item)
	}
	return out, rows.Err()
}

func (s *Store) userTagFacets(agentID string, f Filter, limit int) ([]FacetItem, error) {
	if strings.TrimSpace(f.UserID) == "" {
		return []FacetItem{}, nil
	}
	cond, args := buildWhere(agentID, f, "tag")
	query := `SELECT ut.tag, COUNT(DISTINCT ut.track_id) AS c
		FROM user_tags ut
		JOIN tracks t ON t.agent_id = ut.agent_id AND t.id = ut.track_id
		WHERE ut.user_id = ? AND ut.agent_id = ? AND ` + cond + `
		GROUP BY ut.tag
		ORDER BY c DESC, ut.tag COLLATE NOCASE LIMIT ?`
	qargs := []any{f.UserID, agentID}
	qargs = append(qargs, args...)
	qargs = append(qargs, limit)
	rows, err := s.db.Query(query, qargs...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]FacetItem, 0, 8)
	for rows.Next() {
		var item FacetItem
		if err := rows.Scan(&item.Value, &item.Count); err != nil {
			return nil, err
		}
		out = append(out, item)
	}
	return out, rows.Err()
}

// Facets 返回当前筛选条件下各维度的分面计数；结果按 agentID+筛选条件做短 TTL 缓存。
func (s *Store) Facets(agentID string, f Filter) (Facets, error) {
	key := facetsCacheKey(agentID, f)
	if cached, ok := s.getFacetsCache(key); ok {
		return cached, nil
	}
	s.facetsMu.Lock()
	gen := s.facetsGen
	s.facetsMu.Unlock()
	out, err := s.buildFacets(agentID, f)
	if err != nil {
		return out, err
	}
	s.putFacetsCache(key, out, gen)
	return cloneFacets(out), nil
}

func (s *Store) buildFacets(agentID string, f Filter) (Facets, error) {
	out := Facets{
		Categories: []FacetItem{},
		Langs:      []FacetItem{},
		Exts:       []FacetItem{},
		Tags:       []FacetItem{},
		UserTags:   []FacetItem{},
		Genres:     []FacetItem{},
		Decades:    []FacetItem{},
		Albums:     []FacetItem{},
	}
	var err error
	if out.Categories, err = s.simpleFacets(agentID, f, "category", "category", 100); err != nil {
		return out, err
	}
	langFacets, err := s.simpleFacets(agentID, f, "lang", "lang", 100)
	if err != nil {
		return out, err
	}
	out.Langs = foldLangFacets(langFacets, 100)
	out.Langs, err = s.addLightMusicFacet(agentID, f, out.Langs, 100)
	if err != nil {
		return out, err
	}
	if out.Exts, err = s.simpleFacets(agentID, f, "ext", "ext", 50); err != nil {
		return out, err
	}
	if out.Genres, err = s.simpleFacets(agentID, f, "genre", "genre", 100); err != nil {
		return out, err
	}
	if out.Tags, err = s.tagFacets(agentID, f, 300); err != nil {
		return out, err
	}
	if out.UserTags, err = s.userTagFacets(agentID, f, 300); err != nil {
		return out, err
	}
	if out.Albums, err = s.simpleFacets(agentID, f, "album", "album", 1000); err != nil {
		return out, err
	}

	cond, args := buildWhere(agentID, f, "decade")
	rows, err := s.db.Query(`SELECT (t.year / 10) * 10 AS d, COUNT(*) AS c FROM tracks t
		WHERE `+cond+` AND t.year >= 1900
		GROUP BY d ORDER BY d DESC`, args...)
	if err != nil {
		return out, err
	}
	for rows.Next() {
		var d, c int
		if err := rows.Scan(&d, &c); err != nil {
			rows.Close()
			return out, err
		}
		v := fmt.Sprintf("%d", d)
		out.Decades = append(out.Decades, FacetItem{Value: v, Label: v + "年代", Count: c})
	}
	if err := rows.Close(); err != nil {
		return out, err
	}

	condAll, argsAll := buildWhere(agentID, f, "")
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM tracks t WHERE `+condAll, argsAll...).Scan(&out.Total); err != nil {
		return out, err
	}
	return out, nil
}

// foldLangFacets 把语种分面里同一语种的不同写法折叠为一个入口（计数相加），
// 与 langQueryValues 的筛选展开保持一致，避免「华语」「中文」重复出现。
func foldLangFacets(items []FacetItem, limit int) []FacetItem {
	counts := make(map[string]int, len(items))
	order := make([]string, 0, len(items))
	for _, item := range items {
		v := NormalizeLang(item.Value)
		if v == "" {
			continue
		}
		if _, ok := counts[v]; !ok {
			order = append(order, v)
		}
		counts[v] += item.Count
	}
	out := make([]FacetItem, 0, len(order))
	for _, v := range order {
		out = append(out, FacetItem{Value: v, Count: counts[v]})
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Count != out[j].Count {
			return out[i].Count > out[j].Count
		}
		return strings.ToLower(out[i].Value) < strings.ToLower(out[j].Value)
	})
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out
}

// addLightMusicFacet 把语种是「纯音乐」但带「轻音乐」派生标签的曲目折算成独立的
// 「轻音乐」语种分面值（music-agent 的语种判定仍写纯音乐，轻音乐只体现在
// track_tags 上）。「纯音乐」保持父桶语义，计数包含轻音乐（轻音乐 ⊆ 纯音乐），
// 以便 APP 的「轻音乐」语种 chip 有可选项，且计数与 lang=轻音乐 的筛选结果一致。
func (s *Store) addLightMusicFacet(agentID string, f Filter, items []FacetItem, limit int) ([]FacetItem, error) {
	counts := make(map[string]int, len(items)+2)
	order := make([]string, 0, len(items)+1)
	for _, it := range items {
		v := NormalizeLang(it.Value)
		if v == "" {
			continue
		}
		if _, ok := counts[v]; !ok {
			order = append(order, v)
		}
		counts[v] += it.Count
	}
	directLight := counts[lightMusicLang]
	if _, ok := counts[pureMusicLang]; !ok && directLight == 0 {
		// 曲库里没有纯音乐/轻音乐曲目时不必再查。
		return items, nil
	}
	cond, args := buildWhere(agentID, f, "lang")
	pureValues := langQueryValues([]string{pureMusicLang})
	qargs := append([]any{}, args...)
	qargs = append(qargs, anyArgs(pureValues)...)
	qargs = append(qargs, lightMusicTag)
	query := `SELECT COUNT(*) FROM tracks t WHERE ` + cond + `
		AND t.lang IN (` + placeholders(len(pureValues)) + `)
		AND EXISTS (SELECT 1 FROM track_tags lt WHERE lt.agent_id=t.agent_id AND lt.track_id=t.id AND lt.tag=?)`
	var tagged int
	if err := s.db.QueryRow(query, qargs...).Scan(&tagged); err != nil {
		return nil, err
	}
	if tagged == 0 && directLight == 0 {
		return items, nil
	}
	if directLight > 0 {
		// 历史直接写 lang=轻音乐 的行同样属于纯音乐父桶。
		if _, ok := counts[pureMusicLang]; !ok {
			order = append(order, pureMusicLang)
		}
		counts[pureMusicLang] += directLight
	}
	if _, ok := counts[lightMusicLang]; !ok {
		order = append(order, lightMusicLang)
	}
	counts[lightMusicLang] = directLight + tagged
	out := make([]FacetItem, 0, len(order))
	for _, v := range order {
		out = append(out, FacetItem{Value: v, Count: counts[v]})
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Count != out[j].Count {
			return out[i].Count > out[j].Count
		}
		return strings.ToLower(out[i].Value) < strings.ToLower(out[j].Value)
	})
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out, nil
}

func facetsCacheKey(agentID string, f Filter) string {
	var b strings.Builder
	b.WriteString(agentID)
	b.WriteByte(0)
	b.WriteString(f.Q)
	for _, list := range [][]string{f.IDs, f.Artists, f.Categories, f.Langs, f.Exts, f.Tags, f.Genres, f.Albums} {
		b.WriteByte(0)
		b.WriteString(strings.Join(list, "\x1f"))
	}
	b.WriteByte(0)
	for i, d := range f.Decades {
		if i > 0 {
			b.WriteByte(',')
		}
		fmt.Fprintf(&b, "%d", d)
	}
	b.WriteByte(0)
	b.WriteString(f.Sort)
	b.WriteByte(0)
	b.WriteString(f.UserID)
	b.WriteByte(0)
	fmt.Fprintf(&b, "%d:%d", f.Limit, f.Offset)
	return b.String()
}

func cloneFacetItems(items []FacetItem) []FacetItem {
	if items == nil {
		return nil
	}
	out := make([]FacetItem, len(items))
	copy(out, items)
	return out
}

func cloneFacets(f Facets) Facets {
	f.Categories = cloneFacetItems(f.Categories)
	f.Langs = cloneFacetItems(f.Langs)
	f.Exts = cloneFacetItems(f.Exts)
	f.Tags = cloneFacetItems(f.Tags)
	f.UserTags = cloneFacetItems(f.UserTags)
	f.Genres = cloneFacetItems(f.Genres)
	f.Decades = cloneFacetItems(f.Decades)
	f.Albums = cloneFacetItems(f.Albums)
	return f
}

func (s *Store) getFacetsCache(key string) (Facets, bool) {
	s.facetsMu.Lock()
	defer s.facetsMu.Unlock()
	entry, ok := s.facetsCache[key]
	if !ok {
		return Facets{}, false
	}
	if !time.Now().Before(entry.expiresAt) {
		delete(s.facetsCache, key)
		return Facets{}, false
	}
	return cloneFacets(entry.facets), true
}

func (s *Store) putFacetsCache(key string, facets Facets, gen uint64) {
	s.facetsMu.Lock()
	defer s.facetsMu.Unlock()
	// 构建期间若发生了写操作（generation 变化），丢弃本次结果避免回填旧数据。
	if gen != s.facetsGen {
		return
	}
	if s.facetsCache == nil {
		s.facetsCache = map[string]facetsCacheEntry{}
	}
	now := time.Now()
	if len(s.facetsCache) >= facetsCacheMaxEntries {
		for k, entry := range s.facetsCache {
			if !now.Before(entry.expiresAt) {
				delete(s.facetsCache, k)
			}
		}
		if len(s.facetsCache) >= facetsCacheMaxEntries {
			s.facetsCache = map[string]facetsCacheEntry{}
		}
	}
	s.facetsCache[key] = facetsCacheEntry{
		facets:    cloneFacets(facets),
		expiresAt: now.Add(facetsCacheTTL),
	}
}

func (s *Store) invalidateFacetsCache() {
	s.facetsMu.Lock()
	s.facetsGen++
	if len(s.facetsCache) > 0 {
		s.facetsCache = map[string]facetsCacheEntry{}
	}
	s.facetsMu.Unlock()
}

func (s *Store) Artists(agentID, q, letter string, limit int) ([]ArtistCount, error) {
	if limit <= 0 || limit > 5000 {
		limit = 5000
	}
	conds := []string{"ta.agent_id = ?"}
	args := []any{agentID}
	if q = strings.TrimSpace(q); q != "" {
		conds = append(conds, `ta.name LIKE ? ESCAPE '\'`)
		args = append(args, "%"+escapeLike(q)+"%")
	}
	if letter = strings.TrimSpace(letter); letter != "" {
		if letter == "#" {
			conds = append(conds, `ta.initial NOT BETWEEN 'A' AND 'Z'`)
		} else {
			r := []rune(letter)[0]
			conds = append(conds, `ta.initial = ?`)
			args = append(args, strings.ToUpper(string(r)))
		}
	}
	query := `SELECT ta.name, ta.initial, COUNT(DISTINCT ta.track_id) AS c
		FROM track_artists ta
		JOIN tracks t ON t.agent_id = ta.agent_id AND t.id = ta.track_id
		WHERE ` + strings.Join(conds, " AND ") + `
		GROUP BY ta.name, ta.initial
		ORDER BY c DESC, ta.name COLLATE NOCASE LIMIT ?`
	args = append(args, limit)
	rows, err := s.db.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]ArtistCount, 0, 100)
	for rows.Next() {
		var a ArtistCount
		if err := rows.Scan(&a.Artist, &a.Initial, &a.Count); err != nil {
			return nil, err
		}
		out = append(out, a)
	}
	return out, rows.Err()
}

func normalizeTag(raw string) string {
	t := strings.TrimSpace(raw)
	t = strings.TrimPrefix(t, "#")
	t = strings.Join(strings.Fields(t), " ")
	if t == "" {
		return ""
	}
	if utf8.RuneCountInString(t) > 24 {
		r := []rune(t)
		t = string(r[:24])
	}
	return t
}

func normalizeTags(list []string) []string {
	seen := make(map[string]bool, len(list))
	out := make([]string, 0, len(list))
	for _, raw := range list {
		t := normalizeTag(raw)
		if t == "" || seen[t] {
			continue
		}
		seen[t] = true
		out = append(out, t)
	}
	return out
}

func cleanIDs(ids []string) []string {
	seen := make(map[string]bool, len(ids))
	out := make([]string, 0, len(ids))
	for _, id := range ids {
		id = strings.TrimSpace(id)
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		out = append(out, id)
	}
	return out
}

// UpdateUserTags adds/removes user-defined tags for the given tracks (scoped by user).
func (s *Store) UpdateUserTags(userID, agentID string, trackIDs, add, remove []string) error {
	ids := cleanIDs(trackIDs)
	add = normalizeTags(add)
	remove = normalizeTags(remove)
	if len(ids) == 0 || (len(add) == 0 && len(remove) == 0) {
		return nil
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	now := time.Now().Unix()
	if len(add) > 0 {
		stmt, err := tx.Prepare(`INSERT OR IGNORE INTO user_tags (user_id, agent_id, track_id, tag, created_at) VALUES (?, ?, ?, ?, ?)`)
		if err != nil {
			return err
		}
		for _, id := range ids {
			for _, tag := range add {
				if _, err := stmt.Exec(userID, agentID, id, tag, now); err != nil {
					stmt.Close()
					return err
				}
			}
		}
		stmt.Close()
	}
	if len(remove) > 0 {
		stmt, err := tx.Prepare(`DELETE FROM user_tags WHERE user_id = ? AND agent_id = ? AND track_id = ? AND tag = ?`)
		if err != nil {
			return err
		}
		for _, id := range ids {
			for _, tag := range remove {
				if _, err := stmt.Exec(userID, agentID, id, tag); err != nil {
					stmt.Close()
					return err
				}
			}
		}
		stmt.Close()
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	s.invalidateFacetsCache()
	return nil
}

// AddFavorite 把曲目加入用户的收藏列表（幂等，保留首次收藏顺序）。
// trackJSON 是曲目元数据快照；曲库中暂时缺失该曲目时用于回退展示，
// 传入空串不会清除已有快照。
func (s *Store) AddFavorite(userID, agentID, trackID, trackJSON string) error {
	userID = strings.TrimSpace(userID)
	agentID = strings.TrimSpace(agentID)
	trackID = strings.TrimSpace(trackID)
	trackJSON = strings.TrimSpace(trackJSON)
	if userID == "" || agentID == "" || trackID == "" {
		return nil
	}
	_, err := s.db.Exec(
		`INSERT INTO user_favorites (user_id, agent_id, track_id, track_json, created_at)
		VALUES (?, ?, ?, ?, ?)
		ON CONFLICT(user_id, agent_id, track_id) DO UPDATE SET
			track_json = CASE WHEN excluded.track_json <> '' THEN excluded.track_json ELSE user_favorites.track_json END`,
		userID, agentID, trackID, trackJSON, time.Now().Unix(),
	)
	return err
}

// RemoveFavorite 从用户的收藏列表移除曲目。
func (s *Store) RemoveFavorite(userID, agentID, trackID string) error {
	userID = strings.TrimSpace(userID)
	agentID = strings.TrimSpace(agentID)
	trackID = strings.TrimSpace(trackID)
	if userID == "" || agentID == "" || trackID == "" {
		return nil
	}
	_, err := s.db.Exec(
		`DELETE FROM user_favorites WHERE user_id = ? AND agent_id = ? AND track_id = ?`,
		userID, agentID, trackID,
	)
	return err
}

// ListFavorites 返回用户收藏的曲目（按收藏先后升序），并装配歌手/标签等子信息。
// 曲库中仍存在的曲目以曲库数据为准；已缺失（曲库重建/重命名等）的曲目
// 回退到收藏时保存的元数据快照，保证旧收藏 ID 可被客户端对账映射或恢复。
func (s *Store) ListFavorites(userID, agentID string) ([]Track, error) {
	out := make([]Track, 0)
	userID = strings.TrimSpace(userID)
	agentID = strings.TrimSpace(agentID)
	if userID == "" || agentID == "" {
		return out, nil
	}
	rows, err := s.db.Query(`SELECT f.track_id,
		CASE WHEN t.id IS NULL THEN 0 ELSE 1 END,
		COALESCE(t.rid,''), COALESCE(t.title,''), COALESCE(t.artist,''), COALESCE(t.album,''),
		COALESCE(t.ext,''), COALESCE(t.size,0), COALESCE(t.mtime,0), COALESCE(t.duration,0),
		COALESCE(t.lang,''), COALESCE(t.category,''), COALESCE(t.composer,''), COALESCE(t.genre,''), COALESCE(t.year,0),
		COALESCE(f.track_json,'')
		FROM user_favorites f
		LEFT JOIN tracks t ON t.agent_id = f.agent_id AND t.id = f.track_id
		WHERE f.user_id = ? AND f.agent_id = ?
		ORDER BY f.created_at ASC, f.rowid ASC`, userID, agentID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	catalogIdx := make([]int, 0, len(out))
	catalogTracks := make([]Track, 0, len(out))
	for rows.Next() {
		var trackID string
		var exists int
		var t Track
		var snapshot string
		if err := rows.Scan(&trackID, &exists, &t.RID, &t.Title, &t.Artist, &t.Album, &t.Ext, &t.Size, &t.Mtime,
			&t.Duration, &t.Lang, &t.Category, &t.Composer, &t.Genre, &t.Year, &snapshot); err != nil {
			return nil, err
		}
		if exists == 1 {
			t.ID = trackID
			catalogIdx = append(catalogIdx, len(out))
			catalogTracks = append(catalogTracks, t)
			out = append(out, t)
			continue
		}
		snap := Track{ID: trackID}
		if strings.TrimSpace(snapshot) != "" {
			var parsed Track
			if err := json.Unmarshal([]byte(snapshot), &parsed); err == nil {
				snap = parsed
				// 曲目 ID 以收藏关系为准，避免快照内容被篡改/错配。
				snap.ID = trackID
			}
		}
		out = append(out, snap)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if len(catalogTracks) > 0 {
		if err := s.attachChildren(agentID, userID, catalogTracks); err != nil {
			return nil, err
		}
		for i, idx := range catalogIdx {
			out[idx] = catalogTracks[i]
		}
	}
	return out, nil
}

// DeleteUserTag removes a tag from all tracks owned by the user.
func (s *Store) DeleteUserTag(userID, agentID, rawTag string) error {
	tag := normalizeTag(rawTag)
	if tag == "" {
		return nil
	}
	if agentID == "" {
		_, err := s.db.Exec(`DELETE FROM user_tags WHERE user_id = ? AND tag = ?`, userID, tag)
		if err == nil {
			s.invalidateFacetsCache()
		}
		return err
	}
	_, err := s.db.Exec(`DELETE FROM user_tags WHERE user_id = ? AND agent_id = ? AND tag = ?`, userID, agentID, tag)
	if err == nil {
		s.invalidateFacetsCache()
	}
	return err
}
