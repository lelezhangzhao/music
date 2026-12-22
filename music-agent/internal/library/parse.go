package library

import (
	"bytes"
	"encoding/binary"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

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
	var hdr [12]byte
	if n, err := io.ReadFull(f, hdr[:]); err == nil && n == 12 && string(hdr[0:4]) == "RIFF" && string(hdr[8:12]) == "WAVE" {
		return readWAVTags(f)
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return embeddedTags{}
	}
	m, err := tag.ReadFrom(f)
	if err != nil {
		return embeddedTags{}
	}
	return tagsFromMetadata(m)
}

func tagsFromMetadata(m tag.Metadata) embeddedTags {
	return normalizeEmbeddedTags(embeddedTags{
		Title:       m.Title(),
		Artist:      m.Artist(),
		Album:       m.Album(),
		AlbumArtist: m.AlbumArtist(),
		Composer:    m.Composer(),
		Genre:       m.Genre(),
		Year:        m.Year(),
	})
}

func normalizeEmbeddedTags(tg embeddedTags) embeddedTags {
	tg.Title = trimTagValue(fixTagText(tg.Title))
	tg.Artist = trimTagValue(fixTagText(tg.Artist))
	tg.Album = cleanAlbum(fixTagText(tg.Album))
	tg.AlbumArtist = trimTagValue(fixTagText(tg.AlbumArtist))
	tg.Composer = trimTagValue(fixTagText(tg.Composer))
	tg.Genre = cleanGenre(fixTagText(tg.Genre))
	if tg.Year < 1900 || tg.Year > 2100 {
		tg.Year = 0
	}
	return tg
}

func trimTagValue(s string) string {
	if strings.ContainsRune(s, 0) {
		s = strings.ReplaceAll(s, "\x00", "")
	}
	return strings.TrimSpace(s)
}

// dhowden/tag does not support WAV containers, so RIFF metadata must be read
// directly: the optional "id3 " chunk holds a full ID3v2 tag (UTF-16 Chinese
// works) while LIST/INFO holds fallback RIFF tags (legacy Chinese often turns
// into "????" and is ignored).
func readWAVTags(f *os.File) embeddedTags {
	var id3Tags, infoTags embeddedTags
	hasID3 := false
chunks:
	for {
		var ch [8]byte
		if _, err := io.ReadFull(f, ch[:]); err != nil {
			break chunks
		}
		cid := string(ch[0:4])
		size := int64(binary.LittleEndian.Uint32(ch[4:8]))
		dataStart, err := f.Seek(0, io.SeekCurrent)
		if err != nil || size < 0 {
			break chunks
		}
		switch {
		case (cid == "id3 " || cid == "ID3 ") && !hasID3 && size > 0 && size <= 8<<20:
			buf := make([]byte, size)
			if _, err := io.ReadFull(f, buf); err != nil {
				break chunks
			}
			if m, err := tag.ReadFrom(bytes.NewReader(buf)); err == nil {
				id3Tags = tagsFromMetadata(m)
				hasID3 = true
			}
		case cid == "LIST" && size >= 4 && size <= 1<<20:
			buf := make([]byte, size)
			if _, err := io.ReadFull(f, buf); err != nil {
				break chunks
			}
			if string(buf[:4]) == "INFO" {
				infoTags = normalizeEmbeddedTags(parseWAVInfo(buf[4:]))
			}
		}
		if _, err := f.Seek(dataStart+size+(size&1), io.SeekStart); err != nil {
			break chunks
		}
	}
	return mergeEmbeddedTags(id3Tags, infoTags)
}

func parseWAVInfo(b []byte) embeddedTags {
	var out embeddedTags
	for len(b) >= 8 {
		id := string(b[0:4])
		size := int(binary.LittleEndian.Uint32(b[4:8]))
		if size < 0 || 8+size > len(b) {
			break
		}
		raw := b[8 : 8+size]
		b = b[8+size:]
		if size%2 == 1 && len(b) > 0 {
			b = b[1:]
		}
		if i := bytes.IndexByte(raw, 0); i >= 0 {
			raw = raw[:i]
		}
		val := string(raw)
		if !validWAVInfoValue(val) {
			continue
		}
		switch id {
		case "INAM":
			out.Title = val
		case "IART":
			out.Artist = val
		case "IPRD":
			out.Album = val
		case "IGNR":
			out.Genre = val
		case "ICRD":
			out.Year = parseYearPrefix(val)
		}
	}
	return out
}

func validWAVInfoValue(v string) bool {
	v = strings.TrimSpace(v)
	if v == "" {
		return false
	}
	if !utf8.ValidString(v) {
		return true // legacy GBK bytes; fixed by fixMojibake later
	}
	if strings.ContainsRune(v, utf8.RuneError) {
		return false
	}
	if strings.Count(v, "?") >= 2 {
		return false // lossy "????" replacement of Chinese text
	}
	for _, r := range v {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			return true
		}
	}
	return false
}

func parseYearPrefix(s string) int {
	n, digits := 0, 0
	for _, r := range s {
		if r < '0' || r > '9' || digits >= 4 {
			break
		}
		n = n*10 + int(r-'0')
		digits++
	}
	if digits == 4 && n >= 1900 && n <= 2100 {
		return n
	}
	return 0
}

func mergeEmbeddedTags(primary, fallback embeddedTags) embeddedTags {
	out := primary
	if fallback.Title != "" && (out.Title == "" || (isBadTitle(out.Title) && !isBadTitle(fallback.Title))) {
		out.Title = fallback.Title
	}
	if fallback.Artist != "" && (out.Artist == "" || (hasArtistJunk(out.Artist) && !hasArtistJunk(fallback.Artist))) {
		out.Artist = fallback.Artist
	}
	if out.Album == "" {
		out.Album = fallback.Album
	}
	if out.AlbumArtist == "" {
		out.AlbumArtist = fallback.AlbumArtist
	}
	if out.Composer == "" {
		out.Composer = fallback.Composer
	}
	if out.Genre == "" {
		out.Genre = fallback.Genre
	}
	if out.Year == 0 {
		out.Year = fallback.Year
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
