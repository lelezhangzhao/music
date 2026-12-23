package store

import (
	"testing"
)

// TestLangFilterNeverLeaksOtherLanguages 固化服务端语种筛选的精确语义：
// lang=华语 只会命中 lang 为华语（及其同义写法）的曲目，不会把英语/日语歌带出来。
// 线上「筛华语却看到英文歌」不是这条 SQL 漏的，而是入库数据被判定成了华语。
func TestLangFilterNeverLeaksOtherLanguages(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "zh", Title: "情歌", Artist: "歌手", Ext: "flac", Lang: "华语", Category: "华语"},
		{ID: "en", Title: "Hello", Artist: "Adele", Ext: "mp3", Lang: "英语", Category: "欧美"},
		{ID: "ja", Title: "Lemon", Artist: "米津玄師", Ext: "mp3", Lang: "日语", Category: "日韩"},
		{ID: "yue", Title: "海阔天空", Artist: "Beyond", Ext: "mp3", Lang: "粤语", Category: "粤语"},
		{ID: "none", Title: "无题", Artist: "歌手", Ext: "mp3"},
	}, nil)

	tracks, total, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"华语"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=华语: %v", err)
	}
	if total != 1 || len(tracks) != 1 || tracks[0].ID != "zh" {
		t.Fatalf("lang=华语 got total=%d tracks=%v, want only zh", total, trackIDs(tracks))
	}

	// 同维度多值 OR。
	tracks, total, err = s.List("agent-1", Filter{UserID: "u1", Langs: []string{"华语", "粤语"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=华语,粤语: %v", err)
	}
	if total != 2 || len(tracks) != 2 {
		t.Fatalf("lang=华语,粤语 total=%d tracks=%v, want 2", total, trackIDs(tracks))
	}
	for _, tr := range tracks {
		if tr.Lang != "华语" && tr.Lang != "粤语" {
			t.Fatalf("lang=华语,粤语 leaked track %+v", tr)
		}
	}

	// 语种与其它维度 AND（分类=欧美 + 语种=华语 必须为空）。
	_, total, err = s.List("agent-1", Filter{UserID: "u1", Langs: []string{"华语"}, Categories: []string{"欧美"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=华语 category=欧美: %v", err)
	}
	if total != 0 {
		t.Fatalf("lang=华语 AND category=欧美 total = %d, want 0", total)
	}
}

// TestLangAliasesFoldOnSync 验证入库归一化：同一语种的不同写法统一成桶名，
// 语种分面不再出现「华语 / 中文 / 国语」多个重复入口。
func TestLangAliasesFoldOnSync(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "a", Title: "A", Artist: "甲", Ext: "flac", Lang: "华语", Category: "华语"},
		{ID: "b", Title: "B", Artist: "乙", Ext: "flac", Lang: "中文", Category: "华语"},
		{ID: "c", Title: "C", Artist: "丙", Ext: "flac", Lang: "国语", Category: "华语"},
		{ID: "d", Title: "D", Artist: "丁", Ext: "flac", Lang: "Mandarin", Category: "华语"},
		{ID: "e", Title: "E", Artist: "戊", Ext: "mp3", Lang: "英文", Category: "欧美"},
		{ID: "f", Title: "F", Artist: "己", Ext: "mp3", Lang: " 华 语 ", Category: "华语"},
	}, nil)

	tracks, _, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"华语"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=华语: %v", err)
	}
	if len(tracks) != 5 {
		t.Fatalf("lang=华语 got %v, want 5 tracks (a-f except 英文)", trackIDs(tracks))
	}
	for _, tr := range tracks {
		if tr.Lang != "华语" {
			t.Fatalf("synced track %s lang = %q, want 华语", tr.ID, tr.Lang)
		}
	}
	// 入参也接受同义写法：lang=中文 等价于 lang=华语。
	_, total, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"中文"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=中文: %v", err)
	}
	if total != 5 {
		t.Fatalf("lang=中文 total = %d, want 5", total)
	}

	facets, err := s.Facets("agent-1", Filter{UserID: "u1"})
	if err != nil {
		t.Fatalf("facets: %v", err)
	}
	if c, ok := facetCount(facets.Langs, "华语"); !ok || c != 5 {
		t.Fatalf("langs facet = %+v, want 华语=5 only", facets.Langs)
	}
	for _, dup := range []string{"中文", "国语", "Mandarin", "华 语"} {
		if _, ok := facetCount(facets.Langs, dup); ok {
			t.Fatalf("langs facet still has duplicate bucket %q: %+v", dup, facets.Langs)
		}
	}
	if c, ok := facetCount(facets.Langs, "英语"); !ok || c != 1 {
		t.Fatalf("langs facet = %+v, want 英语=1", facets.Langs)
	}
}

// TestLangFilterMatchesLegacyRowsAndFoldsFacet 验证库里尚未归一化的旧数据
// （直接写入的「中文」「國語」）在 lang=华语 时同样被命中，且分面计数合并。
func TestLangFilterMatchesLegacyRowsAndFoldsFacet(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "a", Title: "A", Artist: "甲", Ext: "flac", Lang: "华语", Category: "华语"},
		{ID: "e", Title: "E", Artist: "戊", Ext: "mp3", Lang: "英语", Category: "欧美"},
	}, nil)
	// 绕过 Sync 写入历史数据，模拟升级前已入库、尚未被重新同步覆盖的行。
	for _, legacy := range []struct{ id, lang string }{
		{"legacy-cn", "中文"},
		{"legacy-tw", "國語"},
	} {
		if _, err := s.db.Exec(`INSERT INTO tracks (agent_id, id, title, artist, ext, lang, category) VALUES (?, ?, ?, ?, ?, ?, ?)`,
			"agent-1", legacy.id, "旧数据", "歌手", "mp3", legacy.lang, "华语"); err != nil {
			t.Fatalf("insert legacy row %s: %v", legacy.id, err)
		}
	}
	s.invalidateFacetsCache()

	tracks, total, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"华语"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=华语: %v", err)
	}
	got := trackIDs(tracks)
	want := map[string]bool{"a": true, "legacy-cn": true, "legacy-tw": true}
	if total != 3 || len(got) != 3 {
		t.Fatalf("lang=华语 got %v total=%d, want a+legacy-cn+legacy-tw", got, total)
	}
	for _, id := range got {
		if !want[id] {
			t.Fatalf("lang=华语 returned unexpected track %q (all=%v)", id, got)
		}
	}

	facets, err := s.Facets("agent-1", Filter{UserID: "u1"})
	if err != nil {
		t.Fatalf("facets: %v", err)
	}
	if c, ok := facetCount(facets.Langs, "华语"); !ok || c != 3 {
		t.Fatalf("langs facet = %+v, want folded 华语=3", facets.Langs)
	}
	if _, ok := facetCount(facets.Langs, "中文"); ok {
		t.Fatalf("langs facet leaked duplicate bucket 中文: %+v", facets.Langs)
	}
	if c, ok := facetCount(facets.Langs, "英语"); !ok || c != 1 {
		t.Fatalf("langs facet = %+v, want 英语=1", facets.Langs)
	}
}

// TestLangDerivedFromLanguageCategoryWhenEmpty 验证空 lang 曲目：只有当 category
// 本身就是语种桶时才回退，编辑类分类（无损专区/车载DJ）不猜语种。
func TestLangDerivedFromLanguageCategoryWhenEmpty(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "empty-zh", Title: "情歌", Artist: "歌手", Ext: "flac", Category: "华语"},
		{ID: "empty-yue", Title: "海阔天空", Artist: "Beyond", Ext: "mp3", Category: "粤语"},
		{ID: "empty-lossless", Title: "钢琴曲", Artist: "群星", Ext: "flac", Category: "无损专区"},
		{ID: "empty-en", Title: "Hello", Artist: "Adele", Ext: "mp3", Lang: "英语", Category: "欧美"},
	}, nil)

	tracks, _, err := s.List("agent-1", Filter{UserID: "u1", Limit: 50})
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	langs := map[string]string{}
	for _, tr := range tracks {
		langs[tr.ID] = tr.Lang
	}
	if langs["empty-zh"] != "华语" || langs["empty-yue"] != "粤语" {
		t.Fatalf("derived langs = %v, want 华语/粤语", langs)
	}
	if langs["empty-lossless"] != "" {
		t.Fatalf("editorial category must not derive a lang, got %q", langs["empty-lossless"])
	}

	zhTracks, total, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"华语"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=华语: %v", err)
	}
	if total != 1 || zhTracks[0].ID != "empty-zh" {
		t.Fatalf("lang=华语 got %v total=%d, want only empty-zh", trackIDs(zhTracks), total)
	}
}

// TestLightMusicIsSubBucketOfPureMusic 验证「轻音乐」是「纯音乐」的子桶：
// 历史直接写 lang=轻音乐 的行，按轻音乐可筛到，按纯音乐也一并带出。
func TestLightMusicIsSubBucketOfPureMusic(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "light", Title: "晨雾", Artist: "轻音乐馆", Ext: "flac", Lang: "轻音乐", Category: "轻音乐", Tags: []string{"轻音乐"}},
		{ID: "light2", Title: "雨后", Artist: "轻音乐馆", Ext: "flac", Lang: "輕音樂", Category: "无损专区", Tags: []string{"#轻音乐"}},
		{ID: "pure", Title: "钢琴曲", Artist: "群星", Ext: "flac", Lang: "纯音乐", Category: "纯音乐", Tags: []string{"纯音乐"}},
		{ID: "zh", Title: "情歌", Artist: "歌手", Ext: "mp3", Lang: "华语", Category: "华语"},
	}, nil)

	light, total, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"轻音乐"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=轻音乐: %v", err)
	}
	if total != 2 || len(light) != 2 {
		t.Fatalf("lang=轻音乐 got %v total=%d, want light+light2", trackIDs(light), total)
	}
	for _, tr := range light {
		if tr.Lang != "轻音乐" {
			t.Fatalf("lang=轻音乐 returned %s with lang %q", tr.ID, tr.Lang)
		}
	}

	// 纯音乐是父桶：轻音乐的曲目同样命中。
	pure, total, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"纯音乐"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=纯音乐: %v", err)
	}
	if total != 3 || len(pure) != 3 {
		t.Fatalf("lang=纯音乐 got %v total=%d, want pure+light+light2", trackIDs(pure), total)
	}

	// tag=轻音乐 命中带标签的曲目（标签归一化会去掉前导 #）。
	tagged, total, err := s.List("agent-1", Filter{UserID: "u1", Tags: []string{"轻音乐"}, Limit: 50})
	if err != nil {
		t.Fatalf("list tag=轻音乐: %v", err)
	}
	if total != 2 || len(tagged) != 2 {
		t.Fatalf("tag=轻音乐 got %v total=%d, want light+light2", trackIDs(tagged), total)
	}

	facets, err := s.Facets("agent-1", Filter{UserID: "u1"})
	if err != nil {
		t.Fatalf("facets: %v", err)
	}
	if c, ok := facetCount(facets.Langs, "轻音乐"); !ok || c != 2 {
		t.Fatalf("langs facet = %+v, want 轻音乐=2", facets.Langs)
	}
	if c, ok := facetCount(facets.Langs, "纯音乐"); !ok || c != 3 {
		t.Fatalf("langs facet = %+v, want 纯音乐=3 (父桶包含轻音乐)", facets.Langs)
	}
	if c, ok := facetCount(facets.Tags, "轻音乐"); !ok || c != 2 {
		t.Fatalf("tags facet = %+v, want 轻音乐=2", facets.Tags)
	}
}

// TestLightMusicTagBridgesLanguageFilter 验证 music-agent 现行写入格式：
// 轻音乐曲目 lang 仍写「纯音乐」，只在 track_tags 上额外打「轻音乐」。
// 服务端需要把它折算成可筛选、可分面的「轻音乐」语种值（轻音乐 ⊆ 纯音乐）。
func TestLightMusicTagBridgesLanguageFilter(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "light-agent", Title: "晨雾", Artist: "轻音乐馆", Ext: "flac", Lang: "纯音乐", Category: "纯音乐", Tags: []string{"纯音乐", "轻音乐"}},
		{ID: "pure-agent", Title: "钢琴曲", Artist: "群星", Ext: "flac", Lang: "纯音乐", Category: "纯音乐", Tags: []string{"纯音乐"}},
		{ID: "zh", Title: "情歌", Artist: "歌手", Ext: "mp3", Lang: "华语", Category: "华语"},
	}, nil)

	light, total, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"轻音乐"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=轻音乐: %v", err)
	}
	if total != 1 || len(light) != 1 || light[0].ID != "light-agent" {
		t.Fatalf("lang=轻音乐 got %v total=%d, want only light-agent", trackIDs(light), total)
	}

	pure, total, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"纯音乐"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=纯音乐: %v", err)
	}
	if total != 2 || len(pure) != 2 {
		t.Fatalf("lang=纯音乐 got %v total=%d, want light-agent+pure-agent", trackIDs(pure), total)
	}

	// 轻音乐与其它语种同维度 OR。
	mixed, total, err := s.List("agent-1", Filter{UserID: "u1", Langs: []string{"轻音乐", "华语"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=轻音乐,华语: %v", err)
	}
	if total != 2 || len(mixed) != 2 {
		t.Fatalf("lang=轻音乐,华语 got %v total=%d, want light-agent+zh", trackIDs(mixed), total)
	}

	// 分面：轻音乐来自派生标签，纯音乐父桶计数包含轻音乐。
	facets, err := s.Facets("agent-1", Filter{UserID: "u1"})
	if err != nil {
		t.Fatalf("facets: %v", err)
	}
	if c, ok := facetCount(facets.Langs, "轻音乐"); !ok || c != 1 {
		t.Fatalf("langs facet = %+v, want 轻音乐=1", facets.Langs)
	}
	if c, ok := facetCount(facets.Langs, "纯音乐"); !ok || c != 2 {
		t.Fatalf("langs facet = %+v, want 纯音乐=2 (含轻音乐)", facets.Langs)
	}
	if c, ok := facetCount(facets.Langs, "华语"); !ok || c != 1 {
		t.Fatalf("langs facet = %+v, want 华语=1", facets.Langs)
	}
	// 以轻音乐为筛选条件时，语种分面仍能拿到同一组计数（分面计算忽略 lang 维度）。
	filtered, err := s.Facets("agent-1", Filter{UserID: "u1", Langs: []string{"轻音乐"}})
	if err != nil {
		t.Fatalf("facets with lang=轻音乐: %v", err)
	}
	if c, ok := facetCount(filtered.Langs, "轻音乐"); !ok || c != 1 {
		t.Fatalf("filtered langs facet = %+v, want 轻音乐=1", filtered.Langs)
	}
	if filtered.Total != 1 {
		t.Fatalf("filtered facets total = %d, want 1", filtered.Total)
	}

	// 用户自建标签不算语种证据：给纯音乐曲目加用户标签「轻音乐」后，
	// lang=轻音乐 仍只返回 agent 打了派生标签的曲目。
	if err := s.UpdateUserTags("u1", "agent-1", []string{"pure-agent"}, []string{"轻音乐"}, nil); err != nil {
		t.Fatalf("update user tags: %v", err)
	}
	light, total, err = s.List("agent-1", Filter{UserID: "u1", Langs: []string{"轻音乐"}, Limit: 50})
	if err != nil {
		t.Fatalf("list lang=轻音乐 after user tag: %v", err)
	}
	if total != 1 || len(light) != 1 || light[0].ID != "light-agent" {
		t.Fatalf("lang=轻音乐 after user tag got %v total=%d, want only light-agent", trackIDs(light), total)
	}
	facets, err = s.Facets("agent-1", Filter{UserID: "u1"})
	if err != nil {
		t.Fatalf("facets after user tag: %v", err)
	}
	if c, ok := facetCount(facets.Langs, "轻音乐"); !ok || c != 1 {
		t.Fatalf("langs facet after user tag = %+v, want 轻音乐=1", facets.Langs)
	}
}

func TestNormalizeLangAndDeriveLang(t *testing.T) {
	langCases := map[string]string{
		"":         "",
		"  ":       "",
		"华语":       "华语",
		"華語":       "华语",
		" 中文 ":     "华语",
		"國語":       "华语",
		"普通话":      "华语",
		"Mandarin": "华语",
		"CHINESE":  "华语",
		" 华 语 ":    "华语",
		"粤语":       "粤语",
		"广东话":      "粤语",
		"英文":       "英语",
		"English":  "英语",
		"轻音乐":      "轻音乐",
		"輕音樂":      "轻音乐",
		"纯音乐":      "纯音乐",
		"未知":       "未知",
		"zh":       "zh",
		"无损专区":     "无损专区",
	}
	for in, want := range langCases {
		if got := NormalizeLang(in); got != want {
			t.Fatalf("NormalizeLang(%q) = %q, want %q", in, got, want)
		}
	}

	deriveCases := []struct{ lang, category, want string }{
		{"", "华语", "华语"},
		{"", "轻音乐", "轻音乐"},
		{"中文", "华语", "华语"},
		{"英语", "华语", "英语"}, // agent 给出的语种优先，不被分类改写
		{"", "无损专区", ""},
		{"", "欧美", ""},
		{"", "日韩", ""},
		{"", "", ""},
	}
	for _, tc := range deriveCases {
		if got := deriveLang(tc.lang, tc.category); got != tc.want {
			t.Fatalf("deriveLang(%q, %q) = %q, want %q", tc.lang, tc.category, got, tc.want)
		}
	}
}

func TestLangQueryValuesExpandsAliases(t *testing.T) {
	got := langQueryValues([]string{"华语", " 华语 ", "", "未知"})
	set := make(map[string]int, len(got))
	for _, v := range got {
		set[v]++
	}
	for _, want := range []string{"华语", "chinese", "mandarin", "中文", "中文歌", "中文歌曲", "国语", "國語", "汉语", "漢語", "普通话", "普通話", "華語", "未知"} {
		if set[want] != 1 {
			t.Fatalf("langQueryValues missing/duplicated %q: %v", want, got)
		}
	}
	if len(set) != 14 {
		t.Fatalf("langQueryValues = %v, want 14 unique values (aliases + unknown, no empty)", got)
	}
	if len(langQueryValues(nil)) != 0 {
		t.Fatal("langQueryValues(nil) should be empty")
	}
}

func trackIDs(tracks []Track) []string {
	out := make([]string, 0, len(tracks))
	for _, tr := range tracks {
		out = append(out, tr.ID)
	}
	return out
}
