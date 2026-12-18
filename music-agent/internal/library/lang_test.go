package library

import "testing"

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
	if albumTrack.Lang != LangChinese || albumTrack.Category != "无损专区" {
		t.Errorf("album track lang/category not inherited: %q/%q", albumTrack.Lang, albumTrack.Category)
	}
	if albumTrack.RID != "60272" {
		t.Errorf("album track rid=%q, want 60272", albumTrack.RID)
	}

	dirTrack := l.buildTrack("b", "61163/song name.mp3", "/nonexistent/song name.mp3", "mp3", 1, 1)
	if dirTrack.Title != "song name" || dirTrack.Artist == "音乐合集" {
		t.Errorf("dir track metadata overwritten: title=%q artist=%q", dirTrack.Title, dirTrack.Artist)
	}
	if dirTrack.Lang != LangChinese || dirTrack.Category != "华语" {
		t.Errorf("dir track lang/category not inherited: %q/%q", dirTrack.Lang, dirTrack.Category)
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

func TestNormalizeLang(t *testing.T) {
	cases := map[string]string{
		"华语":  LangChinese,
		"华 语": LangChinese,
		"韩 语": LangKorean,
		"纯音乐": LangPure,
		"英语":  LangEnglish,
		"":    "",
	}
	for in, want := range cases {
		if got := normalizeLang(in); got != want {
			t.Errorf("normalizeLang(%q)=%q, want %q", in, got, want)
		}
	}
}
