package library

import (
	"context"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"unicode/utf8"
)

func TestCleanTitle(t *testing.T) {
	cases := map[string]string{
		"【提升音质六倍】谁伴我闯荡":       "谁伴我闯荡",
		"卡路里 www.xxx.com":     "卡路里",
		"Se駉rita":             "Señorita",
		"Hello ( )":           "Hello",
		"song.mp3":            "song",
		"A &amp; B":           "A & B",
		"QQ Music":            "QQ Music",
		"song QQ:123456789":   "song",
		"不改音响-xxxx 歌名":        "xxxx 歌名",
		"歌名[音乐下载网站 yym4.com]": "歌名",
		"歌名【www.yym4.com 更多打包下载】": "歌名",
		"foo.flac": "foo",
		"¿¨Â·Àï":   "卡路里",
		"¡¾3D»·ÈÆ¡¿-Animals (UK Radio Edit)": "【3D环绕】-Animals (UK Radio Edit)",
		"°®Äã (DJ BK Remix)":                 "爱你 (DJ BK Remix)",
	}
	for in, want := range cases {
		if got := cleanTitle(in); got != want {
			t.Errorf("cleanTitle(%q)=%q, want %q", in, got, want)
		}
	}
}

func TestCleanArtist(t *testing.T) {
	cases := []struct {
		in       string
		forExcel bool
		want     string
	}{
		{"02抖音快手流行中文", false, ""},
		{"抖音车载音乐&徐酒酒", false, "徐酒酒"},
		{"抖音车载音乐", false, ""},
		{"抖音神曲 | 王歌手", false, "王歌手"},
		{"Groove Coverage-Groove Coverage", false, "Groove Coverage"},
		{"A&B", false, "A / B"},
		{"网络歌手", false, ""},
		{"AC/DC", false, "AC/DC"},
		{"音乐下载网站 yym4.com", false, ""},
		{"王峰 feat. 安静", false, "王峰 / 安静"},
		{"[专辑]张碧晨专辑", false, "[专辑]张碧晨专辑"},
		{"[专辑]张碧晨专辑", true, "张碧晨"},
		{"张碧晨专辑", true, "张碧晨"},
		{"音乐下载网站 yym4.com", true, ""},
		{"G.E.M.µË×ÏÆå", false, "G.E.M.邓紫棋"},
	}
	for _, c := range cases {
		if got := cleanArtist(c.in, c.forExcel); got != c.want {
			t.Errorf("cleanArtist(%q, %v)=%q, want %q", c.in, c.forExcel, got, c.want)
		}
	}
}

func TestCleanAlbum(t *testing.T) {
	cases := map[string]string{
		"律动车载音乐":      "",
		"酷狗音乐":        "",
		"Hello Album": "Hello Album",
		"":            "",
	}
	for in, want := range cases {
		if got := cleanAlbum(in); got != want {
			t.Errorf("cleanAlbum(%q)=%q, want %q", in, got, want)
		}
	}
}

func TestCleanTagTitle(t *testing.T) {
	cases := []struct {
		t, artist, stemRef string
		want               string
	}{
		{"001我的家庭", "", "我的家庭", "我的家庭"},
		{"11-队长&黄礼格", "", "11-队长&黄礼格", "11-队长&黄礼格"},
		{"0.5英里", "", "0.5英里", "0.5英里"},
		{"12.31", "", "", "12.31"},
		{"11-12", "", "", "11-12"},
		{"4.13", "", "", "4.13"},
		{"【提升音质六倍】谁伴我闯荡", "", "", "谁伴我闯荡"},
	}
	for _, c := range cases {
		if got := cleanTagTitle(c.t, c.artist, c.stemRef); got != c.want {
			t.Errorf("cleanTagTitle(%q, %q, %q)=%q, want %q", c.t, c.artist, c.stemRef, got, c.want)
		}
	}
}

func TestStripMetaPrefix(t *testing.T) {
	cases := map[string]string{
		"【提升音质六倍】谁伴我闯荡":  "谁伴我闯荡",
		"【无损】Hello":      "Hello",
		"[Hi-Res] World": "World",
	}
	for in, want := range cases {
		if got := stripMetaPrefix(in); got != want {
			t.Errorf("stripMetaPrefix(%q)=%q, want %q", in, got, want)
		}
	}
}

func TestExcelPair(t *testing.T) {
	cases := []struct {
		name string
		meta *ExcelMeta
		want excelPairResult
	}{
		{
			"title - artist",
			&ExcelMeta{RawTitle: "天下 - 张杰", RawStem: "天下 - 张杰", RawArtist: "张杰"},
			excelPairResult{Title: "天下", Artist: "张杰", Valid: true},
		},
		{
			"artist - title",
			&ExcelMeta{RawTitle: "张杰 - 天下", RawStem: "张杰 - 天下", RawArtist: "张杰"},
			excelPairResult{Title: "天下", Artist: "张杰", Valid: true},
		},
		{
			"title only",
			&ExcelMeta{RawTitle: "天下", RawStem: "天下", RawArtist: "张杰"},
			excelPairResult{Title: "天下", Artist: "张杰", Valid: true},
		},
		{
			"artist equals raw",
			&ExcelMeta{RawTitle: "张杰", RawStem: "张杰", RawArtist: "张杰"},
			excelPairResult{},
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := excelPair(c.meta)
			if got != c.want {
				t.Errorf("excelPair=%+v, want %+v", got, c.want)
			}
		})
	}
}

func TestResolveMetaTitleWithJunkHintKeepsTag(t *testing.T) {
	tg := embeddedTags{Title: "越南鼓DJ重低音抖音神曲", Artist: "夜店之王"}
	title, artist, src := resolveMeta("55057/raw.mp3", "raw.mp3", tg, nil,
		&folderInfo{Orient: "left", SingleSong: true, UniformBad: map[string]bool{}}, nil)
	if title != "越南鼓DJ重低音抖音神曲" || artist != "夜店之王" || src != "tag" {
		t.Errorf("resolveMeta=%q/%q/%q, want tag title preserved", title, artist, src)
	}
}

func TestResolveMetaTagCleanup(t *testing.T) {
	tg := embeddedTags{Title: "001我的家庭", Artist: "儿歌多多"}
	title, artist, src := resolveMeta("61163/我的家庭.mp3", "我的家庭.mp3", tg, nil,
		&folderInfo{Orient: "left", SingleSong: false, UniformBad: map[string]bool{}}, nil)
	if title != "我的家庭" || artist != "儿歌多多" || src != "tag" {
		t.Errorf("resolveMeta=%q/%q/%q, want 我的家庭/儿歌多多/tag", title, artist, src)
	}
}

func TestResolveMetaNestedArtistTitleOrientation(t *testing.T) {
	title, artist, src := resolveMeta("合集/王歌手 - 歌1.mp3", "王歌手 - 歌1.mp3", embeddedTags{}, nil,
		&folderInfo{Orient: "left", SingleSong: false, UniformBad: map[string]bool{}}, nil)
	if title != "歌1" || artist != "王歌手" || src != "file" {
		t.Errorf("resolveMeta=%q/%q/%q, want 歌1/王歌手/file", title, artist, src)
	}
}

func TestResolveMetaSingleSongFolderUsesExcelPair(t *testing.T) {
	meta := &ExcelMeta{
		RawTitle:  "He's a Pirate - Klaus Badelt.mp3",
		RawStem:   "He's a Pirate - Klaus Badelt",
		RawArtist: "Klaus Badelt",
	}
	title, artist, src := resolveMeta("62935/3105_Some Song.flac", "3105_Some Song.flac", embeddedTags{}, meta,
		&folderInfo{Orient: "right", SingleSong: true, UniformBad: map[string]bool{}}, nil)
	if title != "He's a Pirate" || artist != "Klaus Badelt" || src != "excel" {
		t.Errorf("resolveMeta=%q/%q/%q, want He's a Pirate/Klaus Badelt/excel", title, artist, src)
	}
}

func TestResolveMetaMultiFileFolderIgnoresMetaPairTitle(t *testing.T) {
	meta := &ExcelMeta{RawTitle: "合集歌手 - 合集标题", RawStem: "合集歌手 - 合集标题", RawArtist: "合集歌手"}
	title, artist, _ := resolveMeta("60272_专辑/It's Love.wav", "It's Love.wav", embeddedTags{}, meta,
		&folderInfo{Orient: "left", SingleSong: false, UniformBad: map[string]bool{}, MetaArtist: "合集歌手"}, nil)
	if title != "It's Love" || artist != "合集歌手" {
		t.Errorf("multi-file folder title/artist=%q/%q, want It's Love/合集歌手", title, artist)
	}
}

func TestResolveMetaContextArtist(t *testing.T) {
	title, artist, src := resolveMeta("专辑/My Song.mp3", "My Song.mp3", embeddedTags{}, nil,
		&folderInfo{Orient: "left", SingleSong: false, UniformBad: map[string]bool{}, MetaArtist: "某个歌手"}, nil)
	if title != "My Song" || artist != "某个歌手" || src != "ctx" {
		t.Errorf("resolveMeta=%q/%q/%q, want My Song/某个歌手/ctx", title, artist, src)
	}
}

func TestResolveMetaOverrideWins(t *testing.T) {
	ov := &overrideRow{Title: "Online Title", Artist: "Online A / Online B", Source: "qq+netease"}
	title, artist, src := resolveMeta("123_旧歌 - 旧歌手.mp3", "123_旧歌 - 旧歌手.mp3", embeddedTags{}, nil, nil, ov)
	if title != "Online Title" || artist != "Online A / Online B" || src != "qq+netease" {
		t.Errorf("resolveMeta=%q/%q/%q", title, artist, src)
	}
}

func TestTrimTitleArtistSuffix(t *testing.T) {
	cases := [][3]string{
		{"Music - Darude", "Darude", "Music"},
		{"重回汉唐—韩磊", "韩磊", "重回汉唐"},
		{"Blank Space - Taylor Swift", "Taylor Swift", "Blank Space"},
		{"歌名 - A & B", "A / B", "歌名"},
		{"喜欢你-黄家驹", "喜欢你-黄家驹", "喜欢你-黄家驹"},
		{"A - B", "B / C", "A - B"},
		{"歌名", "", "歌名"},
		{"", "王歌手", ""},
	}
	for _, c := range cases {
		if got := trimTitleArtistSuffix(c[0], c[1]); got != c[2] {
			t.Errorf("trimTitleArtistSuffix(%q, %q)=%q, want %q", c[0], c[1], got, c[2])
		}
	}
}

func TestCanonicalFileStem(t *testing.T) {
	cases := []struct {
		rel, title, artist, want string
	}{
		{"123_旧.mp3", "旧歌", "王歌手", "123_旧歌 - 王歌手"},
		{"dir/old.mp3", "旧歌", "王歌手", "旧歌 - 王歌手"},
		{"123_旧.mp3", "旧歌", "A / B", "123_旧歌 - A & B"},
		{"123_旧.mp3", "旧歌", "", "123_旧歌"},
		{"old.mp3", "旧歌", "王歌手", "旧歌 - 王歌手"},
		{"1_x.mp3", "A/B:C", "王歌手", "1_A_B_C - 王歌手"},
		{"1_x.mp3", "", "", "1_未知歌曲"},
	}
	for _, c := range cases {
		if got := canonicalFileStem(c.rel, c.title, c.artist); got != c.want {
			t.Errorf("canonicalFileStem(%q, %q, %q)=%q, want %q", c.rel, c.title, c.artist, got, c.want)
		}
	}
	long := strings.Repeat("长", 100)
	got := canonicalFileStem("1_x.mp3", long, "王歌手")
	if len(got) > maxStemBytes || !utf8.ValidString(got) || strings.HasSuffix(got, " -") || strings.HasSuffix(got, ".") {
		t.Errorf("truncated stem invalid: len=%d %q", len(got), got)
	}
}

func TestResolveCollisionNames(t *testing.T) {
	items := []nameItem{
		{oldRel: "dir/A - 王 (2).mp3", dir: "dir", ext: ".mp3", desiredStem: "A - 王"},
		{oldRel: "dir/A - 王.mp3", dir: "dir", ext: ".mp3", desiredStem: "A - 王"},
		{oldRel: "dir/old.mp3", dir: "dir", ext: ".mp3", desiredStem: "A - 王"},
		{oldRel: "dir/A - 王 (3).mp3", dir: "dir", ext: ".mp3", desiredStem: "A - 王"},
	}
	want := []string{
		"dir/A - 王 (2).mp3",
		"dir/A - 王.mp3",
		"dir/A - 王 (4).mp3",
		"dir/A - 王 (3).mp3",
	}
	got := resolveCollisionNames(items)
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("resolveCollisionNames[%d]=%q, want %q", i, got[i], want[i])
		}
	}
	// Idempotent when re-run with the resulting names.
	items2 := make([]nameItem, len(items))
	for i, it := range items {
		it.oldRel = got[i]
		items2[i] = it
	}
	got2 := resolveCollisionNames(items2)
	for i := range want {
		if got2[i] != want[i] {
			t.Errorf("collision second pass[%d]=%q, want %q", i, got2[i], want[i])
		}
	}

	// A suffix slot and a literal "(2)" desired name must not collide.
	cross := []nameItem{
		{oldRel: "dir/A - B (2).mp3", dir: "dir", ext: ".mp3", desiredStem: "A - B"},
		{oldRel: "dir/x.mp3", dir: "dir", ext: ".mp3", desiredStem: "A - B (2)"},
	}
	crossGot := resolveCollisionNames(cross)
	if crossGot[0] != "dir/A - B (2).mp3" || crossGot[1] != "dir/A - B (2) (2).mp3" {
		t.Errorf("cross collision got %v", crossGot)
	}

	// Locked names are kept; unlocked items move around them.
	locked := []nameItem{
		{oldRel: "dir/X.mp3", dir: "dir", ext: ".mp3", desiredStem: "X", locked: true},
		{oldRel: "dir/Y.mp3", dir: "dir", ext: ".mp3", desiredStem: "X"},
	}
	lockedGot := resolveCollisionNames(locked)
	if lockedGot[0] != "dir/X.mp3" || lockedGot[1] != "dir/X (2).mp3" {
		t.Errorf("locked collision got %v", lockedGot)
	}
}

func TestMatchOnline(t *testing.T) {
	qq := []onlineSong{{Title: "红唇", Artist: "王峰"}}
	ne := []onlineSong{{Title: "红唇", Artist: "王峰"}}
	m, ok := matchOnline("红唇", qq, ne)
	if !ok || m.title != "红唇" || m.artist != "王峰" || m.source != "qq+netease" {
		t.Fatalf("agreed match=%+v ok=%v", m, ok)
	}

	// Combined query "artist title" resolves into clean title/artist.
	qq = []onlineSong{{Title: "彩虹的微笑", Artist: "王心凌"}}
	ne = []onlineSong{{Title: "彩虹的微笑", Artist: "王心凌"}}
	m, ok = matchOnline("王心凌 彩虹的微笑", qq, ne)
	if !ok || m.title != "彩虹的微笑" || m.artist != "王心凌" || !m.combined {
		t.Fatalf("combined match=%+v ok=%v", m, ok)
	}

	// Generic artists are ignored.
	qq = []onlineSong{{Title: "红唇", Artist: "群星"}}
	ne = []onlineSong{{Title: "红唇", Artist: "群星"}}
	if _, ok := matchOnline("红唇", qq, ne); ok {
		t.Fatal("generic artist should be rejected")
	}

	// Conflicting artist with mid-rank other source is rejected.
	qq = []onlineSong{{Title: "断了的弦", Artist: "周杰伦"}}
	ne = []onlineSong{
		{Title: "别的", Artist: "别人"},
		{Title: "断了的弦", Artist: "翻唱歌手"},
	}
	if _, ok := matchOnline("断了的弦", qq, ne); ok {
		t.Fatal("conflicting rank1/rank2 sources should be rejected")
	}

	// Rank-1 against a much weaker match on the other source is accepted.
	ne = []onlineSong{
		{Title: "别的1", Artist: "别人"},
		{Title: "别的2", Artist: "别人"},
		{Title: "别的3", Artist: "别人"},
		{Title: "断了的弦", Artist: "翻唱歌手"},
	}
	m, ok = matchOnline("断了的弦", qq, ne)
	if !ok || m.artist != "周杰伦" || m.source != "qq" {
		t.Fatalf("dominance match=%+v ok=%v", m, ok)
	}

	// Single source only accepts its top result.
	qq = []onlineSong{{Title: "别的", Artist: "别人"}, {Title: "红唇", Artist: "王峰"}}
	if _, ok := matchOnline("红唇", qq, nil); ok {
		t.Fatal("single-source non-top result should be rejected")
	}
	qq = []onlineSong{{Title: "红唇", Artist: "王峰"}}
	m, ok = matchOnline("红唇", qq, nil)
	if !ok || m.source != "qq" {
		t.Fatalf("single-source top match=%+v ok=%v", m, ok)
	}
}

type countingTransport struct {
	calls int32
}

func (c *countingTransport) RoundTrip(*http.Request) (*http.Response, error) {
	atomic.AddInt32(&c.calls, 1)
	return nil, errors.New("unexpected network call")
}

func TestEnrichMissingSkipsStoredOverride(t *testing.T) {
	root := t.TempDir()
	rel := "123_旧歌 - 王歌手.mp3"
	abs := filepath.Join(root, rel)
	if err := os.WriteFile(abs, []byte("not audio"), 0o644); err != nil {
		t.Fatal(err)
	}
	lib, err := Open(root, filepath.Join(t.TempDir(), "library.db"), "")
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer lib.Close()
	if _, err := lib.Scan(); err != nil {
		t.Fatalf("scan: %v", err)
	}
	tracks := lib.AllTracks()
	if len(tracks) != 1 {
		t.Fatalf("tracks=%d, want 1", len(tracks))
	}
	tr := tracks[0]
	tr.Title = "kuwo" // isBadTitle would normally trigger enrichment
	lib.mu.Lock()
	lib.tracks[tr.ID] = tr
	lib.overrides[rel] = overrideRow{
		RelPath: rel, Title: tr.Title, Artist: tr.Artist, Source: "qq",
		Size: tr.Size, Mtime: tr.Mtime, UpdatedAt: 1,
	}
	lib.mu.Unlock()

	oldTransport := enrichHTTPClient.Transport
	ct := &countingTransport{}
	enrichHTTPClient.Transport = ct
	defer func() { enrichHTTPClient.Transport = oldTransport }()

	n, err := lib.EnrichMissing(context.Background(), 0)
	if err != nil {
		t.Fatalf("enrich: %v", err)
	}
	if n != 0 {
		t.Errorf("applied=%d, want 0", n)
	}
	if calls := atomic.LoadInt32(&ct.calls); calls != 0 {
		t.Errorf("network requests=%d, want 0", calls)
	}
}

func TestScanRenamesAndIsIdempotent(t *testing.T) {
	root := t.TempDir()
	writeFile := func(rel string) {
		t.Helper()
		abs := filepath.Join(root, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(abs), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(abs, []byte("not audio"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	writeFile("123_旧歌-王歌手.mp3")
	writeFile("专辑/王歌手 - 歌1.mp3")
	writeFile("专辑/王歌手 - 歌2.mp3")

	dbPath := filepath.Join(t.TempDir(), "library.db")
	lib, err := Open(root, dbPath, "")
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer lib.Close()

	res, err := lib.Scan()
	if err != nil {
		t.Fatalf("scan: %v", err)
	}
	if len(res.Added) != 3 || len(res.Removed) != 0 {
		t.Fatalf("first scan added=%d removed=%d", len(res.Added), len(res.Removed))
	}
	for _, rel := range []string{
		"123_旧歌 - 王歌手.mp3",
		"专辑/歌1 - 王歌手.mp3",
		"专辑/歌2 - 王歌手.mp3",
	} {
		if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(rel))); err != nil {
			t.Errorf("expected renamed file %s: %v", rel, err)
		}
	}
	wantTitles := map[string]string{
		"旧歌": "王歌手",
		"歌1": "王歌手",
		"歌2": "王歌手",
	}
	for _, tr := range lib.AllTracks() {
		wantArtist, ok := wantTitles[tr.Title]
		if !ok || tr.Artist != wantArtist {
			t.Errorf("unexpected track title=%q artist=%q", tr.Title, tr.Artist)
		}
		delete(wantTitles, tr.Title)
	}
	if len(wantTitles) != 0 {
		t.Fatalf("missing tracks: %v", wantTitles)
	}
	if entries, err := os.ReadDir(root); err != nil {
		t.Fatal(err)
	} else {
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), ".renaming-") {
				t.Errorf("leftover temp file %s", e.Name())
			}
		}
	}

	res, err = lib.Scan()
	if err != nil {
		t.Fatalf("second scan: %v", err)
	}
	if !res.Empty() {
		t.Fatalf("second scan should be empty, got added=%d updated=%d removed=%d", len(res.Added), len(res.Updated), len(res.Removed))
	}
	if lib.Count() != 3 {
		t.Fatalf("track count=%d, want 3", lib.Count())
	}
}

func TestScanAppliesOverrideRenamesAndMigratesState(t *testing.T) {
	root := t.TempDir()
	abs := filepath.Join(root, "123_旧歌-王歌手.mp3")
	if err := os.WriteFile(abs, []byte("not audio"), 0o644); err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(t.TempDir(), "library.db")
	lib, err := Open(root, dbPath, "")
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	if _, err := lib.Scan(); err != nil {
		t.Fatalf("scan: %v", err)
	}
	oldRel := "123_旧歌 - 王歌手.mp3"
	tracks := lib.AllTracks()
	if len(tracks) != 1 {
		t.Fatalf("tracks=%d, want 1", len(tracks))
	}
	oldID := tracks[0].ID
	stat, err := os.Stat(filepath.Join(root, oldRel))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := lib.DB().Exec(`INSERT INTO lyrics (track_id, status, source, synced, lines, version)
		VALUES (?, 'ok', 'manual', 1, '[]', 1)`, oldID); err != nil {
		t.Fatalf("insert lyrics: %v", err)
	}
	ov := overrideRow{
		RelPath: oldRel, Title: "新歌", Artist: "新歌手", Source: "qq+netease",
		Size: stat.Size(), Mtime: stat.ModTime().Unix(), UpdatedAt: 1,
	}
	lib.mu.Lock()
	lib.overrides[oldRel] = ov
	lib.mu.Unlock()

	res, err := lib.Scan()
	if err != nil {
		t.Fatalf("override scan: %v", err)
	}
	newRel := "123_新歌 - 新歌手.mp3"
	newID := trackID(newRel)
	if len(res.Added) != 1 || res.Added[0].ID != newID || len(res.Removed) != 1 || res.Removed[0] != oldID {
		t.Fatalf("override scan diff added=%d removed=%v", len(res.Added), res.Removed)
	}
	if _, ok := lib.Track(oldID); ok {
		t.Error("old track id should be gone")
	}
	tr, ok := lib.Track(newID)
	if !ok || tr.Title != "新歌" || tr.Artist != "新歌手" {
		t.Fatalf("new track=%+v ok=%v", tr, ok)
	}
	if _, err := os.Stat(filepath.Join(root, oldRel)); !os.IsNotExist(err) {
		t.Errorf("old file still exists err=%v", err)
	}
	if _, err := os.Stat(filepath.Join(root, newRel)); err != nil {
		t.Errorf("new file missing: %v", err)
	}
	var ovTitle, ovArtist, ovRel string
	if err := lib.DB().QueryRow(`SELECT rel_path, title, artist FROM track_overrides`).Scan(&ovRel, &ovTitle, &ovArtist); err != nil {
		t.Fatalf("query override: %v", err)
	}
	if ovRel != newRel || ovTitle != "新歌" || ovArtist != "新歌手" {
		t.Errorf("override row=%s/%s/%s", ovRel, ovTitle, ovArtist)
	}
	var lyricTrack string
	if err := lib.DB().QueryRow(`SELECT track_id FROM lyrics`).Scan(&lyricTrack); err != nil {
		t.Fatalf("query lyrics: %v", err)
	}
	if lyricTrack != newID {
		t.Errorf("lyrics track_id=%s, want %s", lyricTrack, newID)
	}

	if err := lib.Close(); err != nil {
		t.Fatal(err)
	}
	lib, err = Open(root, dbPath, "")
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer lib.Close()
	if lib.Count() != 1 {
		t.Fatalf("reopened count=%d", lib.Count())
	}
	tr, ok = lib.Track(newID)
	if !ok || tr.Title != "新歌" || tr.Artist != "新歌手" {
		t.Fatalf("reopened track=%+v ok=%v", tr, ok)
	}
	res, err = lib.Scan()
	if err != nil {
		t.Fatalf("post-reopen scan: %v", err)
	}
	if !res.Empty() {
		t.Fatalf("post-reopen scan should be empty, got added=%d updated=%d removed=%d", len(res.Added), len(res.Updated), len(res.Removed))
	}
}

func TestScanRenamesLongFilename(t *testing.T) {
	root := t.TempDir()
	base := "123_" + strings.Repeat("长", 76) + " - 王歌手.mp3"
	if err := os.WriteFile(filepath.Join(root, base), []byte("not audio"), 0o644); err != nil {
		t.Skipf("filesystem rejects long filename: %v", err)
	}
	dbPath := filepath.Join(t.TempDir(), "library.db")
	lib, err := Open(root, dbPath, "")
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer lib.Close()
	if _, err := lib.Scan(); err != nil {
		t.Fatalf("scan: %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, base)); !os.IsNotExist(err) {
		t.Errorf("old long filename still exists err=%v", err)
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 {
		t.Fatalf("entries=%d, want 1", len(entries))
	}
	name := entries[0].Name()
	if strings.HasPrefix(name, ".renaming-") || !strings.HasPrefix(name, "123_长") || len(name) > 255 {
		t.Errorf("unexpected renamed file %q (len=%d)", name, len(name))
	}
	res, err := lib.Scan()
	if err != nil {
		t.Fatalf("second scan: %v", err)
	}
	if !res.Empty() {
		t.Fatalf("second scan should be empty, got added=%d updated=%d removed=%d", len(res.Added), len(res.Updated), len(res.Removed))
	}
}

func TestScanPersistsFolderMeta(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "合集")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"王歌手 - 歌1.mp3", "王歌手 - 歌2.mp3"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("not audio"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	dbPath := filepath.Join(t.TempDir(), "library.db")
	lib, err := Open(root, dbPath, "")
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer lib.Close()
	if _, err := lib.Scan(); err != nil {
		t.Fatalf("scan: %v", err)
	}
	tracks := lib.AllTracks()
	if len(tracks) != 2 {
		t.Fatalf("tracks=%d, want 2", len(tracks))
	}
	for _, tr := range tracks {
		if tr.Artist != "王歌手" || (tr.Title != "歌1" && tr.Title != "歌2") {
			t.Errorf("track=%q/%q, want 歌1|歌2/王歌手", tr.Title, tr.Artist)
		}
	}
	for _, name := range []string{"歌1 - 王歌手.mp3", "歌2 - 王歌手.mp3"} {
		if _, err := os.Stat(filepath.Join(dir, name)); err != nil {
			t.Errorf("canonical file %q missing: %v", name, err)
		}
	}
	var orient string
	if err := lib.DB().QueryRow(`SELECT orient FROM folder_meta WHERE top = ?`, "合集").Scan(&orient); err != nil {
		t.Fatalf("folder_meta missing: %v", err)
	}
	if orient != "right" {
		t.Errorf("folder orient=%q, want right after canonical rename", orient)
	}
	res, err := lib.Scan()
	if err != nil {
		t.Fatalf("second scan: %v", err)
	}
	if !res.Empty() {
		t.Fatalf("second scan should be empty, got added=%d updated=%d removed=%d", len(res.Added), len(res.Updated), len(res.Removed))
	}
	for _, tr := range lib.AllTracks() {
		if tr.Artist != "王歌手" || (tr.Title != "歌1" && tr.Title != "歌2") {
			t.Errorf("after rescan track=%q/%q, want 歌1|歌2/王歌手", tr.Title, tr.Artist)
		}
	}
}
