package library

import (
	"strings"
	"testing"
)

func TestFilenameAndFolderRID(t *testing.T) {
	cases := []struct {
		rel       string
		fileRID   string
		folderRID string
	}{
		{"67096_POWDER SNOW-浜崎あゆみ.mp3", "67096", ""},
		{"60272_专辑/It's Love.wav", "", "60272"},
		{"61163/song name.mp3", "", "61163"},
		{"62935/3105_Klaus.flac", "3105", "62935"},
		{"2024年抖音热歌/Taylor Swift - Blank Space.wav", "", ""},
		{"plain_dir/foo.mp3", "", ""},
	}
	for _, c := range cases {
		if got := filenameRID(c.rel); got != c.fileRID {
			t.Errorf("filenameRID(%q)=%q, want %q", c.rel, got, c.fileRID)
		}
		if got := folderRID(c.rel); got != c.folderRID {
			t.Errorf("folderRID(%q)=%q, want %q", c.rel, got, c.folderRID)
		}
	}
}

func TestBuildTrackFolderMetaOnlyInheritsLangCategory(t *testing.T) {
	l := &Library{
		meta: map[string]ExcelMeta{
			"60272": {RawTitle: "张碧晨合集", RawStem: "张碧晨合集", RawArtist: "合集歌手", Lang: "华 语", Category: "无损专区"},
			"61163": {RawTitle: "U盘车载合集", RawStem: "U盘车载合集", RawArtist: "音乐合集", Lang: "华语", Category: "华语"},
			"62935": {RawTitle: "He's a Pirate - Klaus Badelt.mp3", RawStem: "He's a Pirate - Klaus Badelt", RawArtist: "Klaus Badelt", Lang: "英语", Category: "欧美"},
			"3105":  {RawTitle: "He's a Pirate", RawStem: "He's a Pirate", RawArtist: "Klaus Badelt", Lang: "英语", Category: "欧美"},
		},
		folders: map[string]folderInfo{
			"60272_专辑": {Orient: "left", SingleSong: false, UniformBad: map[string]bool{}, MetaArtist: ""},
			"61163":    {Orient: "left", SingleSong: false, UniformBad: map[string]bool{}, MetaArtist: ""},
		},
	}

	albumTrack := l.buildTrack("a", "60272_专辑/It's Love.wav", "/nonexistent/It's Love.wav", "wav", 1, 1)
	if albumTrack.Title != "It's Love" {
		t.Errorf("album track title overwritten: %q", albumTrack.Title)
	}
	if albumTrack.Artist == "合集歌手" {
		t.Errorf("album track artist overwritten: %q", albumTrack.Artist)
	}
	if albumTrack.Lang != LangEnglish || albumTrack.Category != "无损专区" {
		t.Errorf("album track lang/category wrong: %q/%q", albumTrack.Lang, albumTrack.Category)
	}
	if albumTrack.RID != "60272" {
		t.Errorf("album track rid=%q, want 60272", albumTrack.RID)
	}

	dirTrack := l.buildTrack("b", "61163/song name.mp3", "/nonexistent/song name.mp3", "mp3", 1, 1)
	if dirTrack.Title != "song name" || dirTrack.Artist == "音乐合集" {
		t.Errorf("dir track metadata overwritten: title=%q artist=%q", dirTrack.Title, dirTrack.Artist)
	}
	if dirTrack.Lang != LangEnglish || dirTrack.Category != "欧美" {
		t.Errorf("dir track lang/category wrong: %q/%q", dirTrack.Lang, dirTrack.Category)
	}

	fileMetaTrack := l.buildTrack("c", "62935/3105_He's a Pirate.flac", "/nonexistent/3105_He's a Pirate.flac", "flac", 1, 1)
	if fileMetaTrack.Title != "He's a Pirate" || fileMetaTrack.Artist != "Klaus Badelt" {
		t.Errorf("folder meta not applied: title=%q artist=%q", fileMetaTrack.Title, fileMetaTrack.Artist)
	}
	if fileMetaTrack.Lang != LangEnglish || fileMetaTrack.Category != "欧美" {
		t.Errorf("folder meta lang/category wrong: %q/%q", fileMetaTrack.Lang, fileMetaTrack.Category)
	}
}

func TestBuildTrackSingleSongFolderMetaReliable(t *testing.T) {
	l := &Library{
		meta: map[string]ExcelMeta{
			"62935": {RawTitle: "He's a Pirate - Klaus Badelt.mp3", RawStem: "He's a Pirate - Klaus Badelt", RawArtist: "Klaus Badelt", Lang: "英语", Category: "欧美"},
		},
	}
	tr := l.buildTrack("x", "62935/99999_Some Song.flac", "/nonexistent/99999_Some Song.flac", "flac", 1, 1)
	if tr.Title != "He's a Pirate" || tr.Artist != "Klaus Badelt" {
		t.Errorf("title/artist=%q/%q, want He's a Pirate/Klaus Badelt", tr.Title, tr.Artist)
	}
	if tr.Lang != LangEnglish || tr.Category != "欧美" {
		t.Errorf("lang/category=%q/%q, want 英语/欧美", tr.Lang, tr.Category)
	}
	if tr.RID != "62935" {
		t.Errorf("rid=%q, want 62935", tr.RID)
	}
}

func TestInferLangRules(t *testing.T) {
	cases := []struct {
		name                 string
		title, artist, album string
		genre, category      string
		lyricsStatus, lyrics string
		want                 string
	}{
		{"pure category", "Moonlight", "", "", "", "纯音乐", "", "", LangPure},
		{"pure title", "勇气 (伴奏)", "梁静茹", "", "", "", "", "", LangPure},
		{"pure artist", "梅花三弄", "纯音乐", "", "", "", "", "", LangPure},
		{"instrumental lyrics", "Some Song", "Singer", "", "", "", "instrumental", "", LangPure},
		{"kana", "シオン", "Islet", "", "", "", "", "", LangJapanese},
		{"hangul", "연애의 조건", "BESTie", "", "", "", "", "", LangKorean},
		{"chinese", "不做你的爱人", "张信哲", "", "", "", "", "", LangChinese},
		{"english", "Blank Space", "Taylor Swift", "", "", "", "", "", LangEnglish},
		{"cantonese explicit", "最爱(港风粤语)", "丁家怡", "", "", "", "", "", LangCantonese},
		{"english explicit", "英语启蒙儿歌", "儿童", "", "", "", "", "", LangEnglish},
		{"no evidence", "123", "", "", "", "", "", "", LangUnknown},
		{
			"lyrics english override chinese artist", "Letting Go", "蔡健雅", "", "", "", "ok",
			`[{"time_ms":0,"text":"I'm letting go of you tonight"}]`, LangEnglish,
		},
		{
			"lyrics chinese override english artist", "Hello", "Taylor Swift", "", "", "", "ok",
			`[{"time_ms":0,"text":"你好吗 我很好 谢谢你的爱"}]`, LangChinese,
		},
		{
			"lyrics cantonese markers", "Some Song", "", "", "", "", "ok",
			`[{"time_ms":0,"text":"我唔知點解會咁樣對你"}]`, LangCantonese,
		},
		{
			"lyrics japanese kana", "Some Song", "", "", "", "", "ok",
			`[{"time_ms":0,"text":"さくら さくら 会いたいよ"}]`, LangJapanese,
		},
		{
			"missing lyrics fallback metadata", "Hello", "Adele", "", "", "", "not_found", "", LangEnglish,
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := inferLang(c.title, c.artist, c.album, c.genre, c.category, c.lyricsStatus, c.lyrics)
			if got != c.want {
				t.Fatalf("inferLang=%q, want %q", got, c.want)
			}
		})
	}
}

func TestFixTagText(t *testing.T) {
	cases := map[string]string{
		"¿¨Â·Àï":       "卡路里",
		"G.E.M.µË×ÏÆå": "G.E.M.邓紫棋",
		"38¶È6":        "38度6",
		"Café":         "Café",
		"卡路里":          "卡路里",
		"Plain Title":  "Plain Title",
		"Se駉rita":      "Señorita",
	}
	for in, want := range cases {
		if got := fixTagText(in); got != want {
			t.Errorf("fixTagText(%q)=%q, want %q", in, got, want)
		}
	}
}

func TestResolveTrackLangIgnoresSiteTags(t *testing.T) {
	cases := []struct {
		name     string
		site     string
		title    string
		artist   string
		category string
		lyricsSt string
		lyrics   string
		want     string
	}{
		{"site chinese but hangul title", "华语", "세븐틴", "SEVENTEEN", "华语", "", "", LangKorean},
		{"site chinese but kana title", "华语", "シオン", "Islet", "华语", "", "", LangJapanese},
		{"site chinese but latin only", "华语", "pretty girl", "cheat codes", "华语", "", "", LangEnglish},
		{"site chinese and chinese title", "华语", "爱的画卷", "00回忆带", "华语", "", "", LangChinese},
		{"cantonese site keeps against mandarin lyrics", "粤语", "珍惜", "甄妮", "粤语", "ok",
			`[{"time_ms":0,"text":"你好吗 我很好 谢谢你的爱"}]`, LangCantonese},
		{"cantonese site overridden by kana", "粤语", "シオン", "Islet", "粤语", "", "", LangJapanese},
		{"japanese site keeps latin title without lyrics", "日语", "Ref:rain", "Aimer", "日韩", "not_found", "", LangJapanese},
		{"japanese site corrected by mandarin lyrics", "日语", "Hello", "Singer", "日韩", "ok",
			`[{"time_ms":0,"text":"你好吗 我很好 谢谢你的爱"}]`, LangChinese},
		{"site english corrected by chinese metadata", "英语", "一路生花", "温奕心", "欧美", "", "", LangChinese},
		{"unrecognized lyrics fall back to metadata", "华语", "空心", "光泽", "华语", "ok",
			`[{"time_ms":0,"text":"मेरे साथिया, सो ना जाना कहीं"}]`, LangChinese},
		{"site chinese latin title becomes english", "华语", "Crime Scene", "1 Revolution Music", "华语", "", "", LangEnglish},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := resolveTrackLang(c.site, c.title, c.artist, "", "", c.category, c.lyricsSt, c.lyrics)
			if got != c.want {
				t.Fatalf("resolveTrackLang=%q, want %q", got, c.want)
			}
		})
	}
}

func TestResolveTrackLangIgnoresAlbumAndPlaceholderNoise(t *testing.T) {
	hangulLyrics := `[{"time_ms":0,"text":"사랑해요 그대여 내 곁에 있어줘"}]`
	cases := []struct {
		name                       string
		site, title, artist, album string
		category, lyricsSt, lyrics string
		want                       string
	}{
		{"album huayu edition must not override hangul artist", "华语", "Born again&J style", "이준기", "跨年演唱会2013-2014 华语篇", "华语", "", "", LangKorean},
		{"album hot huayu must not override hangul title", "华语", "단숨에", "普天堡电子乐团", "热门华语262", "无损专区", "", "", LangKorean},
		{"album chinese must not turn english song chinese", "华语", "Hello", "Adele", "2007 Billboard100大HipHop R&B单曲 (上)", "欧美", "not_found", "", LangEnglish},
		{"album chinese must not turn kpop english title chinese", "英语", "DNA", "BTS", "LOVE YOURSELF 承 'Her'", "欧美", "not_found", "", LangKorean},
		{"album traditional char must not turn band song chinese", "英语", "Venus", "FTISLAND", "THE SINGLES COLLECTION (International盤)", "欧美", "not_found", "", LangKorean},
		{"placeholder artist huayu qunxing keeps cantonese site", "粤语", "打工仔", "华语群星", "", "粤语", "", "", LangCantonese},
		{"chinese version marker wins over hangul title", "韩语", "我依然很好（中文填词版）여전히 난 괜찮다(其他)", "戴凤鑫", "", "日韩", "not_found", "", LangChinese},
		{"kpop chinese transliteration corrected by artist list", "华语", "如果", "金泰妍", "", "华语", "not_found", "", LangKorean},
		{"kpop chinese title corrected by artist list", "华语", "少年呀", "BIGBANG", "", "华语", "not_found", "", LangKorean},
		{"kpop hangul lyrics override metadata", "华语", "Oscar", "少女时代", "The Boys The 3rd Album", "华语", "ok", hangulLyrics, LangKorean},
		{"mixed chinese korean collaboration stays chinese", "华语", "恨幸福来过(2018MAMA颁奖典礼)", "林俊杰 / 金钟国", "", "华语", "not_found", "", LangChinese},
		{"chinese version title keeps chinese with kpop artist", "华语", "怦然心动 (国语)", "AOA", "", "华语", "", "", LangChinese},
		{"kpop chinese sub-unit stays chinese", "华语", "你的世界 (Angel)", "EXO-M", "'MAMA' EXO-M The 1st Mini Album", "华语", "not_found", "", LangChinese},
		{"english hint in compilation still applies", "英语", "ABC Song", "贝乐虎", "贝乐虎英文儿歌", "无损专区", "", "", LangEnglish},
		{"ordinary chinese song unaffected", "华语", "十年", "陈奕迅", "黑·白·灰", "华语", "not_found", "", LangChinese},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := resolveTrackLang(c.site, c.title, c.artist, c.album, "", c.category, c.lyricsSt, c.lyrics)
			if got != c.want {
				t.Fatalf("resolveTrackLang=%q, want %q", got, c.want)
			}
		})
	}
}

func TestRemapLangCategory(t *testing.T) {
	cases := []struct {
		category, lang, want string
	}{
		{"华语", LangKorean, "日韩"},
		{"华语", LangJapanese, "日韩"},
		{"华语", LangEnglish, "欧美"},
		{"华语", LangCantonese, "粤语"},
		{"华语", LangChinese, "华语"},
		{"华语", LangPure, "纯音乐"},
		{"欧美", LangChinese, "华语"},
		{"日韩", LangEnglish, "欧美"},
		{"粤语", LangChinese, "华语"},
		{"无损专区", LangEnglish, "无损专区"},
		{"车载DJ", LangChinese, "车载DJ"},
		{"", LangChinese, ""},
	}
	for _, c := range cases {
		if got := remapLangCategory(c.category, c.lang); got != c.want {
			t.Errorf("remapLangCategory(%q, %q)=%q, want %q", c.category, c.lang, got, c.want)
		}
	}
}

func TestFixMojibakePreservesValidChinese(t *testing.T) {
	cases := map[string]string{
		"ÁõÔÃspam": "刘悦spam",
		"MICÄÐÍÅ":  "MIC男团",
		"CoCoÀîçä": "CoCo李玟",
		"ÍõºØAres": "王贺Ares",
		"刘悦spam":   "刘悦spam",
		"MIC男团":    "MIC男团",
		"CoCo李玟":   "CoCo李玟",
		"周Ares":    "周Ares",
		"Se駉rita":  "Señorita",
	}
	for in, want := range cases {
		if got := fixTagText(in); got != want {
			t.Errorf("fixTagText(%q)=%q, want %q", in, got, want)
		}
	}
	rawGBK := string([]byte{0xbd, 0xb2, 0xb2, 0xbb, 0xb3, 0xf6, 0xd4, 0xd9, 0xbc, 0xfb})
	if got := fixTagText(rawGBK); got != "讲不出再见" {
		t.Errorf("fixTagText(raw GBK)=%q, want 讲不出再见", got)
	}
}

func TestResolveMetaReplacementFallsBackToExcel(t *testing.T) {
	meta := &ExcelMeta{
		RawTitle: "讲不出再见 - 谭咏麟.mp3", RawStem: "讲不出再见 - 谭咏麟",
		RawArtist: "谭咏麟", Lang: "华语", Category: "华语",
	}
	bad := "\ufffd\ufffd\ufffd - \ufffd\ufffd.mp3"
	tg := embeddedTags{Title: "\ufffd\ufffd\ufffd", Artist: "\ufffd\ufffd"}
	title, artist, _ := resolveMeta("54364_"+bad, "54364_"+bad, tg, meta, nil, nil)
	if title != "讲不出再见" || artist != "谭咏麟" {
		t.Errorf("title/artist=%q/%q, want 讲不出再见/谭咏麟", title, artist)
	}
}

func TestNormalizeLang(t *testing.T) {
	cases := map[string]string{
		"华语":  LangChinese,
		"华 语": LangChinese,
		"韩 语": LangKorean,
		"纯音乐": LangPure,
		"輕音樂": LangPure,
		"轻音乐": LangPure,
		"英语":  LangEnglish,
		"":    "",
	}
	for in, want := range cases {
		if got := normalizeLang(in); got != want {
			t.Errorf("normalizeLang(%q)=%q, want %q", in, got, want)
		}
	}
}

func TestLangFromLyricsIgnoresProviderPlaceholders(t *testing.T) {
	longEnglish := `[{"time_ms":0,"text":"` + strings.Repeat("la la la ", 20) +
		`未经许可不得翻唱"}]`
	cases := []struct {
		name, status, lines, want string
	}{
		{"placeholder claiming instrumental", "ok",
			`[{"time_ms":0,"text":"此歌曲为没有填词的纯音乐，请您欣赏"}]`, LangPure},
		{"short promo ad ignored", "ok",
			`[{"time_ms":0,"text":"公众号 音影社"}]`, ""},
		{"pack download ad ignored", "ok",
			`[{"time_ms":0,"text":"【熊猫无损音乐www.xmwav.net】更多打包资源下载"}]`, ""},
		{"placeholder with spacing", "ok",
			`[{"time_ms":0,"text":"此歌曲为 没有填词的纯音乐，请欣赏"}]`, LangPure},
		{"instrumental status", "instrumental", "", LangPure},
		{"real english lyrics", "ok",
			`[{"time_ms":0,"text":"I'm letting go of you tonight"}]`, LangEnglish},
		{"long real lyrics keep copyright line", "ok", longEnglish, LangEnglish},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := langFromLyrics(c.status, c.lines); got != c.want {
				t.Fatalf("langFromLyrics=%q, want %q", got, c.want)
			}
		})
	}
}

func TestResolveTrackLangPlaceholderLyrics(t *testing.T) {
	cases := []struct {
		name                   string
		site, title, artist    string
		lyricsSt, lyrics, want string
	}{
		{"provider placeholder marks english track pure", "英语", "Lonely Heart", "The Ventures", "ok",
			`[{"time_ms":0,"text":"此歌曲为没有填词的纯音乐，请您欣赏"}]`, LangPure},
		{"promo ad no longer turns english song chinese", "英语", "Faith", "Kendrick Lamar", "ok",
			`[{"time_ms":0,"text":"公众号 音影社"}]`, LangEnglish},
		{"placeholder narration ignored", "英语", "Open Arms", "庾澄庆", "ok",
			`[{"time_ms":0,"text":"此歌曲为没有填词的口白，请您欣赏"}]`, LangEnglish},
		{"real chinese lyrics still decide language", "英语", "Hello", "Adele", "ok",
			`[{"time_ms":0,"text":"你好吗 我很好 谢谢你的爱"}]`, LangChinese},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := resolveTrackLang(c.site, c.title, c.artist, "", "", "", c.lyricsSt, c.lyrics)
			if got != c.want {
				t.Fatalf("resolveTrackLang=%q, want %q", got, c.want)
			}
		})
	}
}

// 源站语种列标「纯音乐」时不能被汉字专辑/演奏者名改判成华语/英语。
func TestResolveTrackLangPureSite(t *testing.T) {
	cases := []struct {
		name                   string
		site, title, artist    string
		album, category        string
		lyricsSt, lyrics, want string
	}{
		{"pure site keeps latin title with han album", "纯音乐", "Beyond the Sundial", "Bandari", "班得瑞 仙境", "", "", "", LangPure},
		{"pure site keeps song with han artist", "纯音乐", "Victory", "班得瑞", "", "", "", "", LangPure},
		{"pure site still respects real chinese lyrics", "纯音乐", "Some Song", "Bandari", "", "", "ok",
			`[{"time_ms":0,"text":"你好吗 我很好 谢谢你的爱"}]`, LangChinese},
		{"pure category still wins over chinese metadata", "华语", "卡农", "纯音乐", "", "纯音乐", "", "", LangPure},
		{"light music normalizes into pure bucket", "轻音乐", "卡农", "群星", "", "", "", "", LangPure},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := resolveTrackLang(c.site, c.title, c.artist, c.album, "", c.category, c.lyricsSt, c.lyrics)
			if got != c.want {
				t.Fatalf("resolveTrackLang=%q, want %q", got, c.want)
			}
		})
	}
}

// 源站标「英语」且标题是纯拉丁文时，不能被中文歌手名改判成华语。
func TestResolveTrackLangEnglishSiteLatinTitle(t *testing.T) {
	cases := []struct {
		name                string
		site, title, artist string
		want                string
	}{
		{"han artist singing english song", "英语", "Big girl", "尚雯婕", LangEnglish},
		{"han artist english cover", "英语", "Open Arms", "庾澄庆", LangEnglish},
		{"han title stays chinese", "英语", "一路生花", "温奕心", LangChinese},
		{"chinese version marker wins", "英语", "Big girl (中文版)", "尚雯婕", LangChinese},
		{"korean artist still korean", "英语", "DNA", "BTS", LangKorean},
		{"cantonese site untouched", "粤语", "Open Arms", "庾澄庆", LangCantonese},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := resolveTrackLang(c.site, c.title, c.artist, "", "", "", "", "")
			if got != c.want {
				t.Fatalf("resolveTrackLang=%q, want %q", got, c.want)
			}
		})
	}
}
