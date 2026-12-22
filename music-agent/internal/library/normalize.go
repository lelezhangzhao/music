package library

import (
	"html"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/encoding/simplifiedchinese"
	"golang.org/x/text/unicode/norm"
)

var (
	urlRe = regexp.MustCompile(`(?i)(https?://\S+|www\.\S+|[\w.-]+\.(?:com|net|cn|org)(?:/\S*)?)`)

	watermarkTailRe = regexp.MustCompile(`(?i)\s*(?:` +
		`【[^】]{0,120}(?:www\.|\.com|\.net|\.cn|公众号|资源库|音乐下载|无损音乐|熊猫无损|更多打包|打包下载)[^】]{0,120}】` +
		`(?:\s*(?:更多打包下载|更多打包资源下载|更多打包资源))?` +
		`|\[[^\]]{0,120}(?:www\.|\.com|\.net|\.cn|公众号|资源库|音乐下载|无损音乐|熊猫无损|更多打包|打包下载)[^\]]{0,120}\]` +
		`(?:\s*(?:更多打包下载|更多打包资源下载|更多打包资源))?` +
		`)\s*$`)

	contactAdRe = regexp.MustCompile(`(?i)(^|[^0-9A-Za-z])(?:qq|vx|wx|微信|v信)\s*[:：]?\s*(?:[0-9][0-9A-Za-z_-]{3,}|[0-9A-Za-z_-]{3,}[0-9])`)

	qualityAdRe = regexp.MustCompile(`(?i)(?:不改音响|提升[六数八\d]+倍音质|提升音质[六数八\d]+倍|提升\d+倍音质)\s*[-–—]?\s*`)

	mediaExtTailRe = regexp.MustCompile(`(?i)\.(?:mp3|flac|wav|ape|aac|m4a|ogg|wma)\s*$`)

	emptyBracketRe = regexp.MustCompile(`[【\[（(]\s*[】\]）)]`)

	metaTagPrefixRe = regexp.MustCompile(`(?i)^\s*(?:` +
		`【(?:hi-?res|无损|高音质|flac|wav|mp3|hq|320k|mqms|lrc|歌词|纯音乐|提升[^】]{0,12}音质|提升音质[^】]{0,8}|不改音响[^】]*)】` +
		`|\[(?:hi-?res|无损|高音质|flac|wav|mp3|hq|320k|mqms|lrc|歌词)\])\s*`)

	trackPrefixDotRe   = regexp.MustCompile(`^([0-9]{1,3})\s*[.\-、_）)]\s*(.*)$`)
	trackPrefixThreeRe = regexp.MustCompile(`^([0-9]{3})([\x{4e00}-\x{9fff}].*)$`)
	trackPrefixSpaceRe = regexp.MustCompile(`^([0-9]{1,3})\s+([\x{4e00}-\x{9fff}].*)$`)
	trackPrefixAnySpRe = regexp.MustCompile(`^([0-9]{1,3})\s+([^0-9].*)$`)

	timestampSuffixRe = regexp.MustCompile(`_[0-9]{8}_[0-9]{6}$`)
	pureTrackNumRe    = regexp.MustCompile(`^[0-9]{1,3}$`)
	allDigitsRe       = regexp.MustCompile(`^[0-9]+$`)
	nonDigitSpaceRe   = regexp.MustCompile(`[^0-9\s]`)
	trackNumTitleRe   = regexp.MustCompile(`^[0-9]{1,3}(?:\s*[.\-、_)]\s*)?$`)
	bookTitleRe       = regexp.MustCompile(`^([^《》]{1,40})《([^》]{1,120})》(.*)$`)
	trailingNumSfxRe  = regexp.MustCompile(` \([0-9]+\)$`)
	leadingDigitsRe   = regexp.MustCompile(`^([0-9]+)`)

	normCmpStripRe = regexp.MustCompile("[\\s\\x{3000}'\"`.,·!?！？：:；;~\\-_()（）\\[\\]【】《》「」『』|丨｜/\\\\、+]+")

	artistBracketRe = regexp.MustCompile(`[\(（\[【\{｛][^\)）\]】\}｝]{0,120}[\)）\]】\}｝]`)
	artistDashSegRe = regexp.MustCompile(`\s*(?:—{1,3}|-{1,3}|\||｜)\s*`)

	illegalFileCharRe = regexp.MustCompile("[\\\\/:*?\"<>|\\x00-\\x1f]")
)

var junkHints = []string{
	"yym4", "音乐下载网站", "放屁音乐", "fangpi", "熊猫无损", "xmwav", "公众号",
	"更多打包", "音乐网站", "资源库", "音乐导航", "无损音乐", "酷我音乐", "酷狗音乐",
	"不改音响", "提升六倍音质", "提升数倍",
}

// junkArtistHints only invalidate an artist token; they may legitimately appear
// inside song titles (e.g. "车载音乐", "抖音神曲").
var junkArtistHints = []string{
	"抖音快手流行", "车载音乐", "抖音热歌", "快手热歌", "抖音神曲",
	"收藏", "论坛", "舞曲网", "音乐网", "交流群", "试听", "加微信", "进群",
	"分享", "qq群", "q群", "群号", "严禁商用", "谢谢合作",
}

var junkExact = map[string]bool{
	"": true, "未知": true, "未知歌手": true, "未知艺人": true, "unknown": true,
	"unknown artist": true, "kuwo": true, "酷我": true, "kugou": true, "酷狗": true,
	"qqmusic": true, "网易云": true, "网易云音乐": true, "音乐合集": true,
	"音乐下载网站": true, "网络歌手": true, "none": true, "null": true, "n/a": true,
}

var junkAlbumExact = map[string]bool{
	"various": true, "various artists": true, "空": true, "未知专辑": true, "未知唱片": true,
	"律动车载音乐": true,
}

var junkTitleExact = map[string]bool{
	"kuwo": true, "酷我": true, "kugou": true, "酷狗": true, "qqmusic": true,
	"netease": true, "网易云": true, "音乐": true, "music": true, "audio": true,
	"未知": true, "未知歌曲": true, "untitled": true, "track": true, "unknown": true,
}

// fixMojibake repairs common Chinese mojibake patterns:
//  0. Raw GBK bytes stored as an invalid UTF-8 string (ID3v1 tags/filenames).
//  1. GBK bytes decoded as Latin-1 (e.g. "¿¨Â·Àï" -> "卡路里").
//  2. Latin-1 bytes decoded as GBK (e.g. "Se駉rita" -> "Señorita").
func fixMojibake(s string) string {
	if s == "" {
		return s
	}
	if !utf8.ValidString(s) {
		if decoded, err := simplifiedchinese.GB18030.NewDecoder().Bytes([]byte(s)); err == nil {
			out := string(decoded)
			if utf8.ValidString(out) && !strings.ContainsRune(out, utf8.RuneError) && hasHanRune(out) {
				s = out
			}
		}
	}
	runes := []rune(s)
	allLatin1 := true
	nonASCII := 0
	consec := false
	maxRun := 0
	run := 0
	for i, r := range runes {
		if r > 0xFF {
			allLatin1 = false
			break
		}
		if r >= 0x80 {
			nonASCII++
			run++
			if run > maxRun {
				maxRun = run
			}
			if i > 0 && runes[i-1] >= 0x80 {
				consec = true
			}
		} else {
			run = 0
		}
	}
	if allLatin1 && consec && nonASCII >= 2 && (nonASCII*4 >= len(runes) || maxRun >= 4) {
		raw := make([]byte, 0, len(runes))
		for _, r := range runes {
			raw = append(raw, byte(r))
		}
		decoded, err := simplifiedchinese.GB18030.NewDecoder().Bytes(raw)
		if err == nil {
			out := string(decoded)
			hasHan := false
			for _, r := range out {
				if r == utf8.RuneError {
					hasHan = false
					break
				}
				if unicode.Is(unicode.Han, r) {
					hasHan = true
				}
			}
			if hasHan {
				s = out
			}
		}
	}
	// Case 2: recover Latin-1 text that was decoded through GBK.
	// Only a single CJK character can come from a Latin-1 byte pair, and the
	// recovered Latin-1 text must not contain consecutive high bytes; otherwise
	// valid "中文+ASCII" strings such as "刘悦spam" would be re-encoded into
	// mojibake ("ÁõÔÃspam").
	cjk := 0
	asciiLetters := 0
	for _, r := range s {
		if unicode.Is(unicode.Han, r) {
			cjk++
		} else if r < 0x80 && unicode.IsLetter(r) {
			asciiLetters++
		}
	}
	if cjk == 1 && asciiLetters >= 3 {
		encoded, err := simplifiedchinese.GB18030.NewEncoder().Bytes([]byte(s))
		if err == nil {
			fixedRunes := make([]rune, len(encoded))
			fixedAscii := 0
			hasHan := false
			consecutiveHigh := false
			for i, b := range encoded {
				r := rune(b)
				fixedRunes[i] = r
				if unicode.Is(unicode.Han, r) {
					hasHan = true
				} else if r < 0x80 && unicode.IsLetter(r) {
					fixedAscii++
				}
				if i > 0 && b >= 0x80 && encoded[i-1] >= 0x80 {
					consecutiveHigh = true
				}
			}
			if !hasHan && !consecutiveHigh && fixedAscii >= 3 {
				latinLettersOnly := true
				for _, r := range fixedRunes {
					if r >= 0x80 && !unicode.IsLetter(r) {
						latinLettersOnly = false
						break
					}
				}
				accentNextToASCII := false
				if latinLettersOnly {
					for i, r := range fixedRunes {
						if r >= 0xC0 && r <= 0xFF {
							if i > 0 && fixedRunes[i-1] < 0x80 && unicode.IsLetter(fixedRunes[i-1]) {
								accentNextToASCII = true
								break
							}
							if i+1 < len(fixedRunes) && fixedRunes[i+1] < 0x80 && unicode.IsLetter(fixedRunes[i+1]) {
								accentNextToASCII = true
								break
							}
						}
					}
				}
				if accentNextToASCII {
					s = string(fixedRunes)
				}
			}
		}
	}
	return s
}

func hasHanRune(s string) bool {
	for _, r := range s {
		if unicode.Is(unicode.Han, r) {
			return true
		}
	}
	return false
}

func hasReplacementChar(s string) bool {
	return strings.ContainsRune(s, utf8.RuneError)
}

func hasJunk(s string) bool {
	if s == "" {
		return false
	}
	low := strings.ToLower(s)
	for _, h := range junkHints {
		if strings.Contains(low, h) {
			return true
		}
	}
	return urlRe.MatchString(s)
}

func hasArtistJunk(s string) bool {
	if hasJunk(s) {
		return true
	}
	low := strings.ToLower(s)
	for _, h := range junkArtistHints {
		if strings.Contains(low, h) {
			return true
		}
	}
	return false
}

func normSpace(s string) string {
	s = strings.ReplaceAll(s, "\u3000", " ")
	s = strings.ReplaceAll(s, "\u00a0", " ")
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if (r >= 0x200b && r <= 0x200f) || r == 0xfeff {
			continue
		}
		b.WriteRune(r)
	}
	s = b.String()
	return strings.Join(strings.Fields(s), " ")
}

func cleanTitle(t string) string {
	if t == "" {
		return ""
	}
	t = fixMojibake(t)
	t = html.UnescapeString(t)
	t = strings.ReplaceAll(t, `\'`, "'")
	t = normSpace(t)
	t = watermarkTailRe.ReplaceAllString(t, "")
	t = urlRe.ReplaceAllString(t, " ")
	t = normSpace(t)
	t = contactAdRe.ReplaceAllString(t, "${1} ")
	t = qualityAdRe.ReplaceAllString(t, " ")
	t = normSpace(t)
	t = mediaExtTailRe.ReplaceAllString(t, "")
	t = emptyBracketRe.ReplaceAllString(t, " ")
	t = normSpace(t)
	t = strings.Trim(t, " -|_")
	t = trimUnclosedBracketTail(t)
	t = stripUnmatchedBrackets(t)
	return normSpace(t)
}

func bracketDelta(r rune) int {
	switch r {
	case '(', '（', '[', '【', '《', '「', '『', '{', '｛', '〔', '〖':
		return 1
	case ')', '）', ']', '】', '》', '」', '』', '}', '｝', '〕', '〗':
		return -1
	}
	return 0
}

// trimUnclosedBracketTail drops a dangling unbalanced bracket tail left by
// truncated source names such as "Bongodondo (Rivedendo Bene Mix" or "歌名 (".
func trimUnclosedBracketTail(s string) string {
	var stack []int
	for i, r := range s {
		switch bracketDelta(r) {
		case 1:
			stack = append(stack, i)
		case -1:
			if len(stack) > 0 {
				stack = stack[:len(stack)-1]
			}
		}
	}
	if len(stack) == 0 {
		return s
	}
	out := strings.TrimSpace(s[:stack[0]])
	out = strings.TrimRight(out, " -|_–—:：,，、&/")
	return strings.TrimSpace(out)
}

// stripUnmatchedBrackets removes stray closing brackets (e.g. "许秋怡）") and
// leftover opening brackets so they do not leak into metadata.
func stripUnmatchedBrackets(s string) string {
	for pass := 0; pass < 3; pass++ {
		runes := []rune(s)
		drop := make([]bool, len(runes))
		var stack []int
		for i, r := range runes {
			switch bracketDelta(r) {
			case 1:
				stack = append(stack, i)
			case -1:
				if len(stack) > 0 {
					stack = stack[:len(stack)-1]
				} else {
					drop[i] = true
				}
			}
		}
		for _, i := range stack {
			drop[i] = true
		}
		changed := false
		for _, d := range drop {
			if d {
				changed = true
				break
			}
		}
		if !changed {
			return s
		}
		var b strings.Builder
		b.Grow(len(s))
		for i, r := range runes {
			if !drop[i] {
				b.WriteRune(r)
			}
		}
		s = b.String()
	}
	return strings.TrimSpace(s)
}

func artistTokens(a string) []string {
	if a == "" {
		return nil
	}
	a = strings.TrimSpace(a)
	if a == "" {
		return nil
	}
	if strings.EqualFold(a, "ac/dc") {
		return []string{"AC/DC"}
	}
	parts := artistSplitRe.Split(a, -1)
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func collapseRepeatedArtist(a string) string {
	for i := 0; i < len(a); i++ {
		if a[i] != '-' {
			continue
		}
		left := strings.TrimSpace(a[:i])
		right := strings.TrimSpace(a[i+1:])
		if left != "" && right != "" && utf8.RuneCountInString(left) >= 2 && strings.EqualFold(left, right) {
			return left
		}
	}
	return a
}

// stripArtistJunkBrackets removes bracketed watermark fragments such as
// "张杰【熊猫无损音乐www.xmwav.com】" or "群星【小雨收藏】" while keeping
// meaningful brackets like "(Live)" or "[专辑]".
func stripArtistJunkBrackets(a string) string {
	return artistBracketRe.ReplaceAllStringFunc(a, func(m string) string {
		if hasArtistJunk(m) || urlRe.MatchString(m) {
			return " "
		}
		return m
	})
}

// stripJunkArtistSegments drops dash/pipe separated junk fragments such as
// "陈百强-百事高音乐论坛" or "曹芙嘉——迤逦歆秋收藏" without touching clean
// multi-artist strings like "A-Lin" or "Vitamin THC & DJ Kuromi".
func stripJunkArtistSegments(a string) string {
	if !strings.ContainsAny(a, "-—|｜") {
		return a
	}
	parts := artistDashSegRe.Split(a, -1)
	if len(parts) <= 1 {
		return a
	}
	kept := make([]string, 0, len(parts))
	dropped := false
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		if hasArtistJunk(p) || junkExact[strings.ToLower(p)] {
			dropped = true
			continue
		}
		kept = append(kept, p)
	}
	if !dropped {
		return a
	}
	return strings.Join(kept, " - ")
}

func cleanArtist(a string, forExcel bool) string {
	if a == "" {
		return ""
	}
	a = fixMojibake(a)
	a = html.UnescapeString(a)
	a = strings.ReplaceAll(a, `\'`, "'")
	a = normSpace(a)
	a = stripArtistJunkBrackets(a)
	a = normSpace(a)
	if strings.ContainsAny(a, "|｜") {
		parts := regexp.MustCompile(`\s*[|｜]\s*`).Split(a, -1)
		keep := make([]string, 0, len(parts))
		for _, p := range parts {
			p = strings.TrimSpace(p)
			if p == "" || hasArtistJunk(p) || junkExact[strings.ToLower(p)] {
				continue
			}
			keep = append(keep, p)
		}
		a = strings.Join(keep, " / ")
	}
	a = watermarkTailRe.ReplaceAllString(a, "")
	a = urlRe.ReplaceAllString(a, " ")
	a = contactAdRe.ReplaceAllString(a, "${1} ")
	a = normSpace(a)
	if forExcel {
		a = regexp.MustCompile(`^\[专辑\]\s*`).ReplaceAllString(a, "")
		a = regexp.MustCompile(`^【专辑】\s*`).ReplaceAllString(a, "")
		if strings.HasSuffix(a, "专辑") && utf8.RuneCountInString(a) > 2 {
			rs := []rune(a)
			a = strings.TrimSpace(string(rs[:len(rs)-2]))
		}
	}
	for _, h := range []string{"音乐下载网站", "更多打包下载", "更多打包资源下载"} {
		a = strings.ReplaceAll(a, h, "")
	}
	a = stripJunkArtistSegments(a)
	a = strings.Trim(normSpace(a), " -|_")
	a = strings.TrimSpace(collapseRepeatedArtist(a))
	if a == "" {
		return ""
	}
	tokens := make([]string, 0, 4)
	for _, tok := range artistTokens(a) {
		tok = strings.Trim(tok, " -|_")
		tok = strings.TrimSpace(stripUnmatchedBrackets(tok))
		if tok == "" || junkExact[strings.ToLower(tok)] || hasArtistJunk(tok) {
			continue
		}
		tokens = append(tokens, tok)
	}
	if len(tokens) == 0 {
		return ""
	}
	a = strings.Join(tokens, " / ")
	rs := []rune(a)
	if len(rs) > 120 {
		a = strings.TrimSpace(string(rs[:120]))
	}
	return a
}

// trimTitleArtistSuffix removes a redundant trailing artist name from a title
// (e.g. "Music - Darude" with artist "Darude" -> "Music").
func trimTitleArtistSuffix(title, artist string) string {
	if title == "" || artist == "" || title == artist {
		return title
	}
	variants := []string{artist}
	if joined := strings.ReplaceAll(artist, " / ", " & "); joined != artist {
		variants = append(variants, joined, strings.ReplaceAll(artist, " / ", "&"))
	}
	for _, v := range variants {
		if v == "" {
			continue
		}
		for _, sep := range []string{" - ", " – ", " — ", " -", "- ", "-", "–", "—"} {
			suffix := sep + v
			if len(title) > len(suffix) && strings.HasSuffix(title, suffix) {
				if out := strings.TrimSpace(strings.TrimRight(title[:len(title)-len(suffix)], " -–—_")); out != "" {
					return out
				}
			}
		}
	}
	return title
}

func cleanAlbum(a string) string {
	if a == "" {
		return ""
	}
	a = fixMojibake(a)
	a = html.UnescapeString(a)
	a = normSpace(a)
	low := strings.ToLower(a)
	if junkExact[low] || junkAlbumExact[low] {
		return ""
	}
	if hasJunk(a) || strings.Contains(a, "放屁") || strings.Contains(low, "kuwo") ||
		strings.Contains(a, "酷我") || strings.Contains(low, "kugou") || strings.Contains(a, "酷狗") {
		return ""
	}
	if utf8.RuneCountInString(a) > 60 {
		return ""
	}
	return a
}

func stripTrackPrefix(s string) string {
	s = strings.TrimSpace(s)
	if m := trackPrefixDotRe.FindStringSubmatch(s); m != nil {
		rem := strings.TrimSpace(m[2])
		if rem != "" {
			if rem[0] < '0' || rem[0] > '9' {
				return rem
			}
		}
	}
	if m := trackPrefixThreeRe.FindStringSubmatch(s); m != nil {
		return strings.TrimSpace(m[2])
	}
	if m := trackPrefixSpaceRe.FindStringSubmatch(s); m != nil {
		return strings.TrimSpace(m[2])
	}
	return s
}

func stripTrackPrefixAny(s string) string {
	s = strings.TrimSpace(s)
	if m := trackPrefixDotRe.FindStringSubmatch(s); m != nil {
		if rem := strings.TrimSpace(m[2]); rem != "" {
			return rem
		}
	}
	if m := trackPrefixThreeRe.FindStringSubmatch(s); m != nil {
		return strings.TrimSpace(m[2])
	}
	if m := trackPrefixSpaceRe.FindStringSubmatch(s); m != nil {
		return strings.TrimSpace(m[2])
	}
	if m := trackPrefixAnySpRe.FindStringSubmatch(s); m != nil {
		if rem := strings.TrimSpace(m[2]); rem != "" {
			return rem
		}
	}
	return s
}

func stripMetaTagsOnly(s string) string {
	prev := "\x00"
	for s != "" && s != prev {
		prev = s
		s = strings.TrimSpace(metaTagPrefixRe.ReplaceAllString(s, ""))
	}
	return s
}

func stripMetaPrefix(s string) string {
	prev := "\x00"
	for s != "" && s != prev {
		prev = s
		s = metaTagPrefixRe.ReplaceAllString(s, "")
		s = stripTrackPrefix(s)
	}
	return strings.TrimSpace(s)
}

func normCmp(s string) string {
	s = norm.NFKC.String(s)
	s = strings.ToLower(s)
	s = strings.NewReplacer("’", "'", "‘", "'", "“", "\"", "”", "\"").Replace(s)
	return normCmpStripRe.ReplaceAllString(s, "")
}

func sideMatches(cand, ref string) bool {
	cn, rn := normCmp(cand), normCmp(ref)
	if cn == "" || rn == "" {
		return false
	}
	if cn == rn {
		return true
	}
	if utf8.RuneCountInString(rn) >= 2 && (strings.Contains(rn, cn) || strings.Contains(cn, rn)) {
		return true
	}
	return false
}

func artistMatches(cand, ref string) bool {
	if cand == "" || ref == "" {
		return false
	}
	if normCmp(cand) == normCmp(ref) {
		return true
	}
	stripped := strings.ReplaceAll(cand, " / ", "&")
	strippedRef := strings.ReplaceAll(ref, " / ", "&")
	if normCmp(stripped) == normCmp(strippedRef) {
		return true
	}
	rtoks := artistTokens(ref)
	for _, c := range artistTokens(cand) {
		cn := normCmp(c)
		if cn == "" {
			continue
		}
		for _, r := range rtoks {
			rn := normCmp(r)
			if rn == "" {
				continue
			}
			if cn == rn || (utf8.RuneCountInString(rn) >= 2 && (strings.Contains(rn, cn) || strings.Contains(cn, rn))) {
				return true
			}
		}
	}
	return false
}

func isTracknumTitle(t string) bool {
	t = strings.TrimSpace(t)
	if t == "" {
		return false
	}
	return trackNumTitleRe.MatchString(t) && containsDigit(t)
}

func containsDigit(s string) bool {
	for _, r := range s {
		if r >= '0' && r <= '9' {
			return true
		}
	}
	return false
}

func isBadTitle(t string) bool {
	if strings.TrimSpace(t) == "" {
		return true
	}
	if hasReplacementChar(t) {
		return true
	}
	if junkTitleExact[strings.ToLower(strings.TrimSpace(t))] {
		return true
	}
	return hasJunk(t)
}

func splitSeparators(s string) [][2]string {
	var pairs [][2]string
	depthAt := make([]int, len(s)+1)
	depth := 0
	for i, r := range s {
		depthAt[i] = depth
		if d := bracketDelta(r); d > 0 {
			depth++
		} else if d < 0 && depth > 0 {
			depth--
		}
	}
	topLevel := func(p int) bool { return p >= 0 && p < len(depthAt) && depthAt[p] == 0 }
	for _, sep := range []string{" - ", " – ", " — "} {
		if !strings.Contains(s, sep) {
			continue
		}
		var pos []int
		st := 0
		for {
			i := strings.Index(s[st:], sep)
			if i < 0 {
				break
			}
			p := st + i
			st = p + len(sep)
			if !topLevel(p) {
				continue
			}
			pos = append(pos, p)
			if len(pos) >= 5 {
				break
			}
		}
		if len(pos) == 0 {
			continue
		}
		use := pos
		if len(use) > 2 {
			use = []int{pos[0], pos[len(pos)-1]}
		}
		for _, p := range use {
			pairs = append(pairs, [2]string{
				strings.TrimSpace(s[:p]),
				strings.TrimSpace(s[p+len(sep):]),
			})
		}
		return pairs
	}
	for _, sep := range []string{"--", " -", "- ", "-"} {
		if !strings.Contains(s, sep) {
			continue
		}
		var pos []int
		st := 0
		for {
			i := strings.Index(s[st:], sep)
			if i < 0 {
				break
			}
			p := st + i
			st = p + len(sep)
			if !topLevel(p) {
				continue
			}
			if sep == "-" {
				if p > 0 && p < len(s)-1 {
					pos = append(pos, p)
				}
			} else {
				pos = append(pos, p)
			}
		}
		if len(pos) > 4 {
			pos = []int{pos[0], pos[len(pos)-1]}
		}
		for _, p := range pos {
			left := strings.Trim(s[:p], " -_")
			right := strings.Trim(s[p+len(sep):], " -_")
			if left != "" && right != "" {
				pairs = append(pairs, [2]string{left, right})
			}
		}
		if len(pairs) > 0 {
			return pairs
		}
	}
	return pairs
}

func _stripArtistEdges(t, artistRaw string) string {
	ca := cleanArtist(artistRaw, false)
	if ca != "" && t != "" {
		forms := []string{ca}
		for _, each := range strings.Split(ca, " / ") {
			each = strings.TrimSpace(each)
			if each != "" {
				forms = append(forms, each)
			}
		}
		seps := []string{" - ", "-", " – ", " — ", " _ ", "_"}
	outer:
		for _, each := range forms {
			for _, sep := range seps {
				if strings.HasSuffix(t, sep+each) && len(t) > len(sep+each) {
					t = strings.TrimSpace(t[:len(t)-len(sep+each)])
					break outer
				}
				if strings.HasPrefix(t, each+sep) && len(t) > len(each+sep) {
					t = strings.TrimSpace(t[len(each+sep):])
					break outer
				}
			}
		}
		if idx := strings.Index(t, " - "); idx >= 0 {
			left := strings.TrimSpace(t[:idx])
			right := strings.TrimSpace(t[idx+3:])
			if left != "" && right != "" {
				lm := artistMatches(left, artistRaw)
				rm := artistMatches(right, artistRaw)
				if lm && !rm {
					t = right
				} else if rm && !lm {
					t = left
				}
			}
		}
	}
	return t
}

func cleanTagTitle(t, artistRaw, stemRef string) string {
	t0 := stripMetaTagsOnly(cleanTitle(t))
	if t0 == "" {
		return ""
	}
	var forms []string
	addf := func(x string) {
		x = cleanTitle(x)
		if x == "" {
			return
		}
		for _, f := range forms {
			if f == x {
				return
			}
		}
		forms = append(forms, x)
	}
	addf(_stripArtistEdges(t0, artistRaw))
	t1 := stripTrackPrefix(t0)
	if t1 != t0 {
		addf(_stripArtistEdges(t1, artistRaw))
	}
	t2 := stripTrackPrefixAny(t0)
	if t2 != t0 {
		addf(_stripArtistEdges(t2, artistRaw))
	}
	t3 := stripTrackPrefixAny(_stripArtistEdges(t0, artistRaw))
	if t3 != "" {
		addf(_stripArtistEdges(t3, artistRaw))
	}
	if len(forms) == 0 {
		return ""
	}
	if stemRef != "" {
		ns := normCmp(stemRef)
		var matches []string
		for _, f := range forms {
			nf := normCmp(f)
			if nf != "" && strings.Contains(ns, nf) {
				matches = append(matches, f)
			}
		}
		if len(matches) > 0 {
			best := matches[0]
			for _, m := range matches[1:] {
				if utf8.RuneCountInString(normCmp(m)) > utf8.RuneCountInString(normCmp(best)) {
					best = m
				}
			}
			if trackPrefixSpaceRe.MatchString(best) || trackPrefixThreeRe.MatchString(best) {
				if stripped := stripTrackPrefix(best); stripped != "" && stripped != best {
					for _, m := range matches {
						if m == stripped {
							best = stripped
							break
						}
					}
				}
			}
			return best
		}
	}
	if len(forms) >= 2 && trackPrefixDotRe.MatchString(t0) {
		// Only prefer forced-stripped form when the prefix is separated by a
		// non-digit delimiter (so titles like "11-12" keep their leading digits).
		if m := trackPrefixDotRe.FindStringSubmatch(t0); m != nil {
			rem := strings.TrimSpace(m[2])
			if rem != "" && (rem[0] < '0' || rem[0] > '9') {
				return forms[len(forms)-1]
			}
		}
	}
	return forms[0]
}

func makeStemVariants(baseStem string, nested bool) []string {
	s0 := cleanTitle(baseStem)
	var variants []string
	add := func(v string) {
		v = cleanTitle(v)
		if v == "" {
			return
		}
		for _, x := range variants {
			if x == v {
				return
			}
		}
		variants = append(variants, v)
	}
	add(s0)
	s1 := timestampSuffixRe.ReplaceAllString(s0, "")
	if s1 != s0 {
		add(s1)
	}
	if strings.Contains(s0, "_") && (nested || utf8.RuneCountInString(s0) > 45) {
		segs := strings.Split(s0, "_")
		for k := 1; k < len(segs); k++ {
			add(strings.Join(segs[k:], "_"))
		}
		if len(segs) == 2 && pureTrackNumRe.MatchString(strings.TrimSpace(segs[1])) {
			add(segs[0])
		}
	}
	var out []string
	addOut := func(x string) {
		x = cleanTitle(x)
		if x == "" {
			return
		}
		for _, y := range out {
			if y == x {
				return
			}
		}
		out = append(out, x)
	}
	for _, v := range variants {
		vm := v
		prev := "\x00"
		for vm != "" && vm != prev {
			prev = vm
			vm = strings.TrimSpace(metaTagPrefixRe.ReplaceAllString(vm, ""))
		}
		addOut(stripMetaPrefix(v))
		addOut(vm)
	}
	return out
}

type candPair struct {
	title, artist, dir string
}

func splitCandidatePairs(text string) []candPair {
	s := cleanTitle(text)
	prev := "\x00"
	for s != "" && s != prev {
		prev = s
		s = strings.TrimSpace(metaTagPrefixRe.ReplaceAllString(s, ""))
	}
	if s == "" {
		return nil
	}
	s = strings.TrimSpace(dupSuffixRe.ReplaceAllString(s, ""))
	out := make([]candPair, 0, 6)
	out = append(out, candPair{cleanTitle(s), "", ""})
	for _, lr := range splitSeparators(s) {
		left := cleanTitle(lr[0])
		right := cleanTitle(lr[1])
		if left == "" || right == "" {
			continue
		}
		out = append(out, candPair{left, cleanArtist(right, false), "right"})
		out = append(out, candPair{right, cleanArtist(left, false), "left"})
	}
	seen := make(map[[2]string]bool, len(out))
	res := make([]candPair, 0, len(out))
	for _, c := range out {
		if c.title == "" {
			continue
		}
		k := [2]string{c.title, c.artist}
		if seen[k] {
			continue
		}
		seen[k] = true
		res = append(res, c)
	}
	return res
}

type excelPairResult struct {
	Title  string
	Artist string
	Valid  bool
}

// excelPair resolves an Excel row's raw title/artist into a (title, artist)
// pair, honoring the "歌手 - 歌名" / "歌名 - 歌手" directions.
func excelPair(meta *ExcelMeta) excelPairResult {
	if meta == nil {
		return excelPairResult{}
	}
	raw := strings.TrimSpace(meta.RawStem)
	if raw == "" && meta.RawTitle != "" {
		raw = cleanTitle(excelExtRe.ReplaceAllString(strings.TrimSpace(meta.RawTitle), ""))
	}
	ea := strings.TrimSpace(meta.RawArtist)
	if ea == "" {
		ea = cleanArtist(meta.RawArtist, true)
	}
	if raw == "" && ea == "" {
		return excelPairResult{}
	}
	raw = strings.TrimSpace(regexp.MustCompile(`^\[专辑\]\s*`).ReplaceAllString(raw, ""))
	if raw == "" {
		if ea != "" {
			return excelPairResult{Title: cleanTitle(ea), Artist: "", Valid: true}
		}
		return excelPairResult{}
	}
	pairs := splitSeparators(raw)
	if len(pairs) == 0 {
		if ea != "" && (normCmp(raw) == normCmp(ea) || normCmp(raw) == normCmp(strings.ReplaceAll(ea, " / ", "&"))) {
			return excelPairResult{}
		}
		return excelPairResult{Title: cleanTitle(raw), Artist: ea, Valid: true}
	}
	if ea != "" {
		forms := map[string]bool{normCmp(ea): true}
		forms[normCmp(ea+"专辑")] = true
		forms[normCmp("[专辑]"+ea)] = true
		toks := artistTokens(ea)
		if len(toks) > 1 {
			for _, join := range []string{"&", "、", " ", "/"} {
				trimmed := make([]string, 0, len(toks))
				for _, t := range toks {
					trimmed = append(trimmed, strings.TrimSpace(t))
				}
				forms[normCmp(strings.Join(trimmed, join))] = true
			}
		}
		for _, p := range pairs {
			if forms[normCmp(p[0])] {
				return excelPairResult{Title: cleanTitle(p[1]), Artist: ea, Valid: true}
			}
			if forms[normCmp(p[1])] {
				return excelPairResult{Title: cleanTitle(p[0]), Artist: ea, Valid: true}
			}
		}
	}
	for _, p := range pairs {
		l2 := cleanTitle(p[0])
		r2 := cleanArtist(p[1], false)
		if l2 != "" && r2 != "" {
			return excelPairResult{Title: l2, Artist: r2, Valid: true}
		}
	}
	l2 := cleanTitle(pairs[0][0])
	if l2 != "" {
		return excelPairResult{Title: l2, Artist: ea, Valid: true}
	}
	return excelPairResult{}
}

func looksReliableMetaPair(meta *ExcelMeta, rawStemFull string, nested, singleSong bool) *excelPairResult {
	pair := excelPair(meta)
	if !pair.Valid || pair.Title == "" {
		return nil
	}
	if !nested {
		return &pair
	}
	if singleSong {
		return &pair
	}
	raw := ""
	if meta != nil {
		raw = strings.TrimSpace(meta.RawStem)
		if raw == "" && meta.RawTitle != "" {
			raw = cleanTitle(excelExtRe.ReplaceAllString(strings.TrimSpace(meta.RawTitle), ""))
		}
	}
	if raw != "" && rawStemFull != "" && normCmp(raw) != "" && normCmp(raw) == normCmp(rawStemFull) {
		return &pair
	}
	return nil
}

func stemOf(name string) string {
	base := name
	i := strings.LastIndex(base, "/")
	if i >= 0 {
		base = base[i+1:]
	}
	j := strings.LastIndex(base, ".")
	if j > 0 {
		return base[:j]
	}
	return base
}

func sanitizeFilePart(s string) string {
	s = illegalFileCharRe.ReplaceAllString(s, "_")
	s = normSpace(s)
	return strings.Trim(s, " .")
}

func truncateBytes(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	var b strings.Builder
	n := 0
	for _, r := range s {
		rl := utf8.RuneLen(r)
		if n+rl > maxBytes {
			break
		}
		b.WriteRune(r)
		n += rl
	}
	return b.String()
}

const maxStemBytes = 185

// canonicalFileStem builds the canonical file stem "歌名 - 歌手" (or "歌名" when
// artist is empty), preserving the top-level numeric RID prefix.
func canonicalFileStem(rel, title, artist string) string {
	title = sanitizeFilePart(title)
	if title == "" {
		title = "未知歌曲"
	}
	fileArtist := strings.ReplaceAll(artist, " / ", " & ")
	fileArtist = sanitizeFilePart(fileArtist)
	stem := title
	if fileArtist != "" {
		stem = title + " - " + fileArtist
	}
	nested := strings.Contains(rel, "/")
	if !nested {
		if rid := filenameRID(rel); rid != "" {
			stem = rid + "_" + stem
		}
	}
	if len(stem) > maxStemBytes {
		stem = strings.TrimRight(truncateBytes(stem, maxStemBytes), " -.")
	}
	if stem == "" {
		stem = "未知歌曲"
	}
	return stem
}

func fileExtPreserve(base string) string {
	i := strings.LastIndex(base, ".")
	if i > 0 {
		return base[i:]
	}
	return ""
}
