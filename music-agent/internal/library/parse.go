package library

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/dhowden/tag"
)

var (
	leadingRIDRe   = regexp.MustCompile(`^(\d+)_`)
	dupSuffixRe    = regexp.MustCompile(`\s*[\(（]\d+[\)）]\s*$`)
	metaTagRe      = regexp.MustCompile(`(?i)\s*\[(mqms|hi-res|flac|320k|hq|无损|高音质)\]\s*`)
	multiSpaceRe   = regexp.MustCompile(`\s+`)
	numericGenreRe = regexp.MustCompile(`^\d+(?:[_-]\d+)*$`)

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
	Title       string
	Artist      string
	Album       string
	AlbumArtist string
	Composer    string
	Genre       string
	Year        int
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
	out.AlbumArtist = strings.TrimSpace(fixTagText(m.AlbumArtist()))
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
	return fixMojibake(s)
}

var junkGenres = map[string]bool{
	"": true, "kuwo": true, "kugou": true, "qqmusic": true, "netease": true,
	"unknown": true, "other": true, "misc": true, "none": true, "null": true,
	"music": true, "audio": true, "various": true, "unknown genre": true,
	"未知": true, "未知流派": true,
}

var junkGenreHints = []string{
	".com", ".cn", ".net", "www.", "http", "分享", "收藏", "公众号",
	"影音", "上传", "首发", "推广", "qq", "音乐群",
}

func cleanGenre(raw string) string {
	g := strings.TrimSpace(raw)
	if g == "" {
		return ""
	}
	low := strings.ToLower(g)
	if junkGenres[low] {
		return ""
	}
	if numericGenreRe.MatchString(g) {
		return ""
	}
	for _, hint := range junkGenreHints {
		if strings.Contains(low, hint) {
			return ""
		}
	}
	if len([]rune(g)) > 40 {
		return ""
	}
	return g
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
