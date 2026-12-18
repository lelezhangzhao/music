package library

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"unicode"

	"github.com/dhowden/tag"
	"golang.org/x/text/encoding/simplifiedchinese"
)

var (
	leadingRIDRe = regexp.MustCompile(`^(\d+)_`)
	dupSuffixRe  = regexp.MustCompile(`\s*[\(（]\d+[\)）]\s*$`)
	metaTagRe    = regexp.MustCompile(`(?i)\s*\[(mqms|hi-res|flac|320k|hq|无损|高音质)\]\s*`)
	multiSpaceRe = regexp.MustCompile(`\s+`)

	artistSplitRe = regexp.MustCompile(`(?i)\s*(?:&|/|,|，|、|;|；|×|\+)\s*|\s+(?:feat\.?|ft\.?|featuring|vs\.?)\s+`)

	reLive   = regexp.MustCompile(`(?i)(\blive\b|现场|演唱会|音乐会)`)
	reAccomp = regexp.MustCompile(`(?i)(伴奏|karaoke|instrumental|\binst\.?\b)`)
	reDJ     = regexp.MustCompile(`(?i)((^|[^a-z])dj([^a-z]|$)|舞曲)`)
	reRemix  = regexp.MustCompile(`(?i)(remix|\brmx\b)`)
	reMedley = regexp.MustCompile(`(?i)(串烧|medley)`)
	reCover  = regexp.MustCompile(`(?i)(翻唱|\bcover\b)`)
	rePure   = regexp.MustCompile(`纯音乐|轻音乐`)
	reDuet   = regexp.MustCompile(`(?i)(对唱|合唱|\bduet\b)`)
	reClip   = regexp.MustCompile(`片段|剪辑|试听`)
)

// ParseFilename extracts title/artist heuristically from names like:
//
//	66251_王峰 - 红唇.flac  -> artist=王峰, title=红唇
//	66260_童年老家-赵媛媛.mp3 -> title=童年老家, artist=赵媛媛
func ParseFilename(name string) (title, artist string) {
	base := strings.TrimSuffix(filepath.Base(name), filepath.Ext(name))
	base = leadingRIDRe.ReplaceAllString(base, "")
	base = dupSuffixRe.ReplaceAllString(base, "")
	base = metaTagRe.ReplaceAllString(base, " ")
	base = strings.TrimSpace(multiSpaceRe.ReplaceAllString(base, " "))
	base = strings.Trim(base, " _-")
	if base == "" {
		return "", ""
	}
	if idx := strings.Index(base, " - "); idx >= 0 {
		left := strings.TrimSpace(base[:idx])
		right := strings.TrimSpace(base[idx+3:])
		artist, title = left, right
	} else if idx := strings.LastIndex(base, "-"); idx > 0 && idx < len(base)-1 {
		left := strings.TrimSpace(base[:idx])
		right := strings.TrimSpace(base[idx+1:])
		title, artist = left, right
	} else {
		title = base
	}
	return strings.TrimSpace(title), strings.TrimSpace(artist)
}

type embeddedTags struct {
	Title    string
	Artist   string
	Album    string
	Composer string
	Genre    string
	Year     int
}

func readAllTags(path string) embeddedTags {
	f, err := os.Open(path)
	if err != nil {
		return embeddedTags{}
	}
	defer f.Close()
	m, err := tag.ReadFrom(f)
	if err != nil {
		return embeddedTags{}
	}
	var out embeddedTags
	out.Title = strings.TrimSpace(fixTagText(m.Title()))
	out.Artist = strings.TrimSpace(fixTagText(m.Artist()))
	out.Album = cleanAlbum(fixTagText(m.Album()))
	out.Composer = strings.TrimSpace(fixTagText(m.Composer()))
	out.Genre = cleanGenre(fixTagText(m.Genre()))
	out.Year = m.Year()
	if out.Year < 1900 || out.Year > 2100 {
		out.Year = 0
	}
	return out
}

// fixTagText repairs common mojibake where GBK bytes were decoded as Latin-1
// by the tag reader (e.g. "¿¨Â·Àï" -> "卡路里").
func fixTagText(s string) string {
	if s == "" {
		return s
	}
	runes := []rune(s)
	nonASCII := 0
	for _, r := range runes {
		if r < 0x80 {
			continue
		}
		if r > 0xFF {
			return s
		}
		nonASCII++
	}
	if nonASCII < 2 || nonASCII*3 < len(runes) {
		return s
	}
	raw := make([]byte, 0, len(runes))
	for _, r := range runes {
		raw = append(raw, byte(r))
	}
	decoded, err := simplifiedchinese.GB18030.NewDecoder().Bytes(raw)
	if err != nil {
		return s
	}
	out := string(decoded)
	cjk := 0
	for _, r := range out {
		if unicode.Is(unicode.Han, r) {
			cjk++
		}
	}
	if cjk < 1 {
		return s
	}
	return out
}

var junkGenres = map[string]bool{
	"": true, "kuwo": true, "kugou": true, "qqmusic": true, "netease": true,
	"unknown": true, "other": true, "misc": true, "none": true, "null": true,
	"music": true, "audio": true, "various": true, "unknown genre": true,
}

func cleanGenre(raw string) string {
	g := strings.TrimSpace(raw)
	if g == "" {
		return ""
	}
	if junkGenres[strings.ToLower(g)] {
		return ""
	}
	if len([]rune(g)) > 40 {
		return ""
	}
	return g
}

var junkAlbums = map[string]bool{
	"": true, "kuwo": true, "kugou": true, "qqmusic": true, "netease": true,
	"unknown": true, "none": true, "null": true, "空": true, "未知": true,
	"未知专辑": true, "未知唱片": true,
}

func cleanAlbum(raw string) string {
	a := strings.TrimSpace(raw)
	if a == "" {
		return ""
	}
	low := strings.ToLower(a)
	if junkAlbums[low] {
		return ""
	}
	if strings.Contains(low, "公众号") || strings.Contains(low, "kuwo") ||
		strings.Contains(low, "酷我") || strings.Contains(low, "kugou") ||
		strings.Contains(low, "酷狗") {
		return ""
	}
	if len([]rune(a)) > 60 {
		return ""
	}
	return a
}

// splitArtists splits combined artist strings such as "A&B" / "A, B" / "A feat. B"
// into individual people, keeping dedicated group names like AC/DC intact.
func splitArtists(artist string) []string {
	artist = strings.TrimSpace(artist)
	if artist == "" || artist == "未知歌手" {
		return nil
	}
	if strings.EqualFold(artist, "ac/dc") {
		return []string{"AC/DC"}
	}
	parts := artistSplitRe.Split(artist, -1)
	seen := make(map[string]bool, len(parts))
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		name := strings.TrimSpace(p)
		if name == "" || name == "未知歌手" || seen[name] {
			continue
		}
		seen[name] = true
		out = append(out, name)
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// deriveTags produces lightweight system "version/scene" tags from the title.
func deriveTags(title, category, lang string) []string {
	text := strings.TrimSpace(title)
	if text == "" && category == "" && lang == "" {
		return nil
	}
	tags := make([]string, 0, 4)
	add := func(tag string) {
		for _, t := range tags {
			if t == tag {
				return
			}
		}
		tags = append(tags, tag)
	}
	if reLive.MatchString(text) {
		add("现场")
	}
	if reAccomp.MatchString(text) {
		add("伴奏")
	}
	if reDJ.MatchString(text) {
		add("DJ")
	}
	if reRemix.MatchString(text) {
		add("Remix")
	}
	if reMedley.MatchString(text) {
		add("串烧")
	}
	if reCover.MatchString(text) {
		add("翻唱")
	}
	if category == "纯音乐" || lang == "纯音乐" || rePure.MatchString(text) {
		add("纯音乐")
	}
	if reDuet.MatchString(text) {
		add("合唱")
	}
	if reClip.MatchString(text) {
		add("片段")
	}
	if len(tags) == 0 {
		return nil
	}
	return tags
}

// filenameRID returns the numeric ID prefix of the file name (e.g. 12345_song.mp3 -> 12345).
func filenameRID(rel string) string {
	base := filepath.Base(filepath.FromSlash(rel))
	if m := leadingRIDRe.FindStringSubmatch(base); len(m) == 2 {
		return m[1]
	}
	return ""
}

// folderRID returns the numeric ID of the top-level directory, which may be a
// pure number (61163) or start with a numeric prefix (60272_album).
func folderRID(rel string) string {
	parts := strings.Split(filepath.ToSlash(rel), "/")
	if len(parts) <= 1 {
		return ""
	}
	seg := parts[0]
	if seg == "" {
		return ""
	}
	if allDigits(seg) {
		return seg
	}
	if m := leadingRIDRe.FindStringSubmatch(seg); len(m) == 2 {
		return m[1]
	}
	return ""
}

func ridFromRel(rel string) string {
	if rid := filenameRID(rel); rid != "" {
		return rid
	}
	return folderRID(rel)
}

func allDigits(s string) bool {
	if s == "" {
		return false
	}
	for _, r := range s {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}
