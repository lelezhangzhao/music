package library

import (
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func encodeID3Text(s string) []byte {
	buf := []byte{1, 0xff, 0xfe}
	for _, r := range s {
		if r < 0x10000 {
			buf = append(buf, byte(r), byte(r>>8))
		} else {
			r -= 0x10000
			hi := 0xd800 + (r >> 10)
			lo := 0xdc00 + (r & 0x3ff)
			buf = append(buf, byte(hi), byte(hi>>8), byte(lo), byte(lo>>8))
		}
	}
	return append(buf, 0, 0)
}

func id3v23Frame(id, text string) []byte {
	payload := encodeID3Text(text)
	frame := make([]byte, 10+len(payload))
	copy(frame[0:4], id)
	binary.BigEndian.PutUint32(frame[4:8], uint32(len(payload)))
	copy(frame[10:], payload)
	return frame
}

func id3v23Tag(frames ...[]byte) []byte {
	body := bytes.Join(frames, nil)
	size := len(body)
	hdr := []byte{'I', 'D', '3', 3, 0, 0,
		byte(size>>21) & 0x7f, byte(size>>14) & 0x7f, byte(size>>7) & 0x7f, byte(size) & 0x7f}
	return append(hdr, body...)
}

func wavChunk(id string, data []byte) []byte {
	b := make([]byte, 8+len(data)+len(data)%2)
	copy(b[0:4], id)
	binary.LittleEndian.PutUint32(b[4:8], uint32(len(data)))
	copy(b[8:], data)
	return b
}

func wavInfoChunk(kv ...[2]string) []byte {
	var buf bytes.Buffer
	buf.WriteString("INFO")
	for _, p := range kv {
		data := append([]byte(p[1]), 0)
		buf.Write(wavChunk(p[0], data))
	}
	return wavChunk("LIST", buf.Bytes())
}

func buildWAV(chunks ...[]byte) []byte {
	body := bytes.Join(chunks, nil)
	out := make([]byte, 12)
	copy(out[0:4], "RIFF")
	binary.LittleEndian.PutUint32(out[4:8], uint32(4+len(body)))
	copy(out[8:12], "WAVE")
	return append(out, body...)
}

func writeTempWAV(t *testing.T, data []byte) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "test.wav")
	if err := os.WriteFile(p, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestReadAllTagsWAVID3(t *testing.T) {
	id3 := id3v23Tag(
		id3v23Frame("TIT2", "我找到这条路"),
		id3v23Frame("TPE1", "YLwyou收藏"),
		id3v23Frame("TPE2", "群星"),
		id3v23Frame("TALB", "的高王中王-荷东1"),
	)
	wav := buildWAV(
		wavChunk("fmt ", make([]byte, 16)),
		wavChunk("data", []byte{0, 0}),
		wavInfoChunk([2]string{"INAM", "Fallback Name"}, [2]string{"IART", "???"}),
		wavChunk("id3 ", id3),
	)
	tg := readAllTags(writeTempWAV(t, wav))
	if tg.Title != "我找到这条路" || tg.Artist != "YLwyou收藏" || tg.AlbumArtist != "群星" || tg.Album != "的高王中王-荷东1" {
		t.Fatalf("readAllTags WAV ID3 = %+v", tg)
	}
}

func TestReadAllTagsWAVInfoFallback(t *testing.T) {
	wav := buildWAV(
		wavChunk("fmt ", make([]byte, 16)),
		wavChunk("data", []byte{0, 0}),
		wavInfoChunk(
			[2]string{"INAM", "Fallback Song"},
			[2]string{"IART", "Some Artist"},
			[2]string{"IGNR", "Pop"},
			[2]string{"ICRD", "2008-05-01"},
		),
	)
	tg := readAllTags(writeTempWAV(t, wav))
	if tg.Title != "Fallback Song" || tg.Artist != "Some Artist" || tg.Genre != "Pop" || tg.Year != 2008 {
		t.Fatalf("readAllTags WAV INFO = %+v", tg)
	}

	// Lossy "????" / "CD??13" INFO values must be ignored.
	lossy := buildWAV(
		wavChunk("fmt ", make([]byte, 16)),
		wavInfoChunk([2]string{"INAM", "??????(???/???)"}, [2]string{"ITRK", "CD??13"}),
	)
	if tg := readAllTags(writeTempWAV(t, lossy)); tg.Title != "" {
		t.Fatalf("lossy INFO title should be ignored, got %q", tg.Title)
	}
}

func TestReadAllTagsWAVMergesFallback(t *testing.T) {
	id3 := id3v23Tag(
		id3v23Frame("TIT2", "公众号：小草新剧社"),
		id3v23Frame("TPE1", "张振宇【小雨收藏】"),
	)
	wav := buildWAV(
		wavChunk("fmt ", make([]byte, 16)),
		wavInfoChunk([2]string{"INAM", "Fallback Song"}, [2]string{"IART", "Fallback Artist"}),
		wavChunk("id3 ", id3),
	)
	tg := readAllTags(writeTempWAV(t, wav))
	if tg.Title != "Fallback Song" || tg.Artist != "Fallback Artist" {
		t.Fatalf("merge fallback = %+v", tg)
	}
}

func TestResolveMetaWAVJunkTagsAndBracketSplit(t *testing.T) {
	fin := &folderInfo{Orient: "right", SingleSong: false, UniformBad: map[string]bool{}}
	tg := normalizeEmbeddedTags(embeddedTags{Title: "我找到这条路", Artist: "YLwyou收藏", AlbumArtist: "群星"})
	title, artist, _ := resolveMeta("14864/的高王中王·荷东(wav - )_01. 我找到这条路.wav", "的高王中王·荷东(wav - )_01. 我找到这条路.wav", tg, nil, fin, nil)
	if title != "我找到这条路" || artist != "群星" {
		t.Fatalf("resolveMeta WAV junk = %q/%q", title, artist)
	}

	tg = normalizeEmbeddedTags(embeddedTags{Title: "01 中国一家人", Artist: "张振宇【小雨收藏】", AlbumArtist: "张振宇"})
	title, artist, _ = resolveMeta("14864/群星 -《慢摇坊 - 张振宇DJ》E]_01. 01 中国一家人.wav", "群星 -《慢摇坊 - 张振宇DJ》E]_01. 01 中国一家人.wav", tg, nil, fin, nil)
	if title != "中国一家人" || artist != "张振宇" {
		t.Fatalf("resolveMeta WAV track prefix = %q/%q", title, artist)
	}

	title, artist, _ = resolveMeta("18950/现代爱情故事（张智霖 - 许秋怡）.wav", "现代爱情故事（张智霖 - 许秋怡）.wav",
		normalizeEmbeddedTags(embeddedTags{Title: "现代爱情故事（张智霖/许秋怡）"}),
		&ExcelMeta{RawTitle: "现代爱情故事（张智霖-许秋怡）.wav", RawStem: "现代爱情故事（张智霖-许秋怡）", RawArtist: "许秋怡）"},
		&folderInfo{Orient: "right", SingleSong: true, UniformBad: map[string]bool{}, MetaArtist: "许秋怡）"}, nil)
	if artist != "许秋怡" || !strings.Contains(title, "现代爱情故事") {
		t.Fatalf("resolveMeta artist bracket tail = %q/%q", title, artist)
	}
}

func TestSplitSeparatorsIgnoresBracketedDash(t *testing.T) {
	if pairs := splitSeparators("现代爱情故事（张智霖 - 许秋怡）"); len(pairs) != 0 {
		t.Fatalf("bracketed dash should not split: %v", pairs)
	}
	if pairs := splitSeparators("想着她(DJ小鱼儿 - Extended-mix)128"); len(pairs) != 0 {
		t.Fatalf("bracketed dash should not split: %v", pairs)
	}
	pairs := splitSeparators("正云 - 下定决心忘记你(DJ子平 D - 别人")
	if len(pairs) == 0 || pairs[0][0] != "正云" || pairs[0][1] != "下定决心忘记你(DJ子平 D - 别人" {
		t.Fatalf("top-level split = %v", pairs)
	}
	pairs = splitSeparators("A-B(C - D)")
	if len(pairs) == 0 || pairs[0][0] != "A" || pairs[0][1] != "B(C - D)" {
		t.Fatalf("fallback dash split = %v", pairs)
	}
}

func TestCleanTitleTruncatedBrackets(t *testing.T) {
	cases := map[string]string{
		"Bongodondo (Rivedendo Bene Mix": "Bongodondo",
		"风居住的街道（Piano ver） (":            "风居住的街道（Piano ver）",
		"哥哥不是人 (":                        "哥哥不是人",
		"爱不会绝迹((Live)":                   "爱不会绝迹",
		"姹紫嫣红组】妄想税【国人UTAU音源东方栀子&石榴石":                  "姹紫嫣红组妄想税",
		"现代爱情故事（张智霖/许秋怡）":                             "现代爱情故事（张智霖/许秋怡）",
		"When I Gorw Up (To Be A Man":                 "When I Gorw Up",
		"CAN'T STOP THE FEELING! (Original Song from": "CAN'T STOP THE FEELING!",
	}
	for in, want := range cases {
		if got := cleanTitle(in); got != want {
			t.Errorf("cleanTitle(%q)=%q, want %q", in, got, want)
		}
	}
}

func TestCleanArtistJunkAndStrayBrackets(t *testing.T) {
	cases := map[string]string{
		"张杰【熊猫无损音乐www.xmwav.com】更多打包资源下载": "张杰",
		"群星【小雨收藏】":             "群星",
		"张振宇【小雨收藏】":            "张振宇",
		"YLwyou收藏":             "",
		"HIFI交流群300080909分享试听": "",
		"陈百强-百事高音乐论坛":          "陈百强",
		"曹芙嘉——迤逦歆秋收藏":          "曹芙嘉",
		"[枫情音乐论坛]-陈红":          "陈红",
		"许秋怡）":                 "许秋怡",
		"[Hi":                  "Hi",
		"[专辑]张碧晨专辑":            "[专辑]张碧晨专辑",
		"A-Lin":                "A-Lin",
		"所有内容仅供试听 / 严禁商用 / 谢谢合作！！": "",
	}
	for in, want := range cases {
		if got := cleanArtist(in, false); got != want {
			t.Errorf("cleanArtist(%q)=%q, want %q", in, got, want)
		}
	}
}
