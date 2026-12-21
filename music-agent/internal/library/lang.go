package library

import (
	"encoding/json"
	"regexp"
	"strings"
	"unicode"
)

const (
	LangChinese   = "华语"
	LangEnglish   = "英语"
	LangJapanese  = "日语"
	LangKorean    = "韩语"
	LangCantonese = "粤语"
	LangPure      = "纯音乐"
	LangUnknown   = "未知"
)

var (
	rePureMusic = regexp.MustCompile(`(?i)(纯音乐|純音樂|轻音乐|輕音樂|钢琴曲|鋼琴曲|胎教|白噪音|助眠|催眠曲|背景音乐|背景音樂)`)

	explicitLangPatterns = []struct {
		lang string
		re   *regexp.Regexp
	}{
		{LangCantonese, regexp.MustCompile(`(?i)粤语|粵語|粤語|广东话|廣東話`)},
		{LangJapanese, regexp.MustCompile(`(?i)日语|日語|日文|日本語`)},
		{LangKorean, regexp.MustCompile(`(?i)韩语|韓語|韩文|韓文|한국어`)},
		{LangEnglish, regexp.MustCompile(`(?i)英语|英語|英文|\benglish\b`)},
		{LangChinese, regexp.MustCompile(`(?i)华语|華語|国语|國語|汉语|漢語|中文|普通话|普通話|\bmandarin\b`)},
	}

	cantoneseMarkers = map[rune]bool{
		'嘅': true, '咗': true, '唔': true, '係': true, '佢': true, '哋': true,
		'冇': true, '喺': true, '嚟': true, '睇': true, '咁': true, '嘢': true,
		'啲': true, '嗰': true, '咩': true, '乜': true, '攞': true, '揾': true,
		'瞓': true, '嘞': true, '啱': true, '冧': true, '嬲': true, '㗎': true,
	}
)

type lyricsLine struct {
	Text string `json:"text"`
}

// normalizeLang cleans up language values coming from the spreadsheet or tags.
func normalizeLang(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if fields := strings.Fields(s); len(fields) > 0 {
		s = strings.Join(fields, "")
	}
	switch s {
	case "华语", "中文", "国语", "汉语", "普通话":
		return LangChinese
	case "英语", "英文":
		return LangEnglish
	case "日语", "日文":
		return LangJapanese
	case "韩语", "韩文":
		return LangKorean
	case "粤语", "粤語", "广东话":
		return LangCantonese
	case "纯音乐":
		return LangPure
	default:
		return s
	}
}

// langFromLyrics detects the language of a lyrics record stored in SQLite.
func langFromLyrics(status, linesJSON string) string {
	switch strings.TrimSpace(status) {
	case "instrumental":
		return LangPure
	case "ok":
	default:
		return ""
	}
	if strings.TrimSpace(linesJSON) == "" {
		return ""
	}
	var lines []lyricsLine
	if err := json.Unmarshal([]byte(linesJSON), &lines); err != nil {
		return ""
	}
	var b strings.Builder
	for _, ln := range lines {
		b.WriteString(ln.Text)
		b.WriteByte('\n')
	}
	return detectScriptLang(b.String(), true)
}

func isPureMusic(title, artist, album, genre, category string) bool {
	if strings.Contains(category, "纯音乐") || strings.Contains(artist, "纯音乐") {
		return true
	}
	for _, s := range []string{title, album, genre} {
		if s == "" {
			continue
		}
		if rePure.MatchString(s) || reAccomp.MatchString(s) || rePureMusic.MatchString(s) {
			return true
		}
	}
	return false
}

// inferLang assigns a language from metadata and optional lyrics hints.
// It returns "未知" when there is not enough evidence to guess.
func inferLang(title, artist, album, genre, category, lyricsStatus, lyricsLines string) string {
	return resolveTrackLang("", title, artist, album, genre, category, lyricsStatus, lyricsLines)
}

// resolveTrackLang determines a track's language from its actual text instead
// of trusting the source site's annotation. The site category is only used for
// the pure-music bucket; siteLang is a fallback and a tie-breaker for specific
// labels such as Cantonese/Japanese/Korean.
func resolveTrackLang(siteLang, title, artist, album, genre, category, lyricsStatus, lyricsLines string) string {
	site := normalizeLang(siteLang)
	if isPureMusic(title, artist, album, genre, category) {
		return LangPure
	}
	if strings.TrimSpace(lyricsStatus) == "instrumental" {
		return LangPure
	}
	hintText := strings.Join([]string{title, album, genre, artist}, " ")
	for _, p := range explicitLangPatterns {
		if p.re.MatchString(hintText) {
			return p.lang
		}
	}
	metaText := strings.Join([]string{title, artist, album}, " ")
	if l := detectStrongScript(metaText); l != "" {
		return l
	}
	if l := langFromLyrics(lyricsStatus, lyricsLines); l != "" && l != LangUnknown {
		// Cantonese lyrics are often written in standard Chinese characters, so
		// Mandarin/English lyric detection must not overwrite a Cantonese label.
		if site != LangCantonese || (l != LangChinese && l != LangEnglish) {
			return l
		}
	}
	switch site {
	case LangCantonese:
		return LangCantonese
	case LangJapanese, LangKorean:
		return site
	}
	if l := detectScriptLang(metaText, false); l != "" {
		return l
	}
	if site != "" {
		return site
	}
	return LangUnknown
}

// detectStrongScript reports scripts that unambiguously identify a language.
func detectStrongScript(text string) string {
	var kana, hangul int
	for _, r := range text {
		switch {
		case unicode.Is(unicode.Hiragana, r) || unicode.Is(unicode.Katakana, r):
			kana++
		case unicode.Is(unicode.Hangul, r):
			hangul++
		}
	}
	if kana > 0 {
		return LangJapanese
	}
	if hangul > 0 {
		return LangKorean
	}
	return ""
}

// remapLangCategory keeps the site's language-like category buckets consistent
// with the recomputed language. Editorial categories (无损专区/车载DJ/etc.) are
// preserved as-is.
func remapLangCategory(category, lang string) string {
	switch category {
	case LangChinese, "欧美", "日韩", LangCantonese:
	default:
		return category
	}
	switch lang {
	case LangChinese:
		return LangChinese
	case LangCantonese:
		return LangCantonese
	case LangEnglish:
		return "欧美"
	case LangJapanese, LangKorean:
		return "日韩"
	case LangPure:
		return LangPure
	default:
		return category
	}
}

func detectScriptLang(text string, lyrics bool) string {
	var kana, hangul, han, latin, other, cantonese int
	for _, r := range text {
		switch {
		case unicode.Is(unicode.Hiragana, r) || unicode.Is(unicode.Katakana, r):
			kana++
		case unicode.Is(unicode.Hangul, r):
			hangul++
		case unicode.Is(unicode.Han, r):
			han++
			if cantoneseMarkers[r] {
				cantonese++
			}
		case unicode.Is(unicode.Latin, r):
			latin++
		case unicode.IsLetter(r):
			other++
		}
	}
	if kana > 0 {
		return LangJapanese
	}
	if hangul > 0 {
		return LangKorean
	}
	if other > 0 && other >= han+latin && other >= 4 {
		return LangUnknown
	}
	if lyrics {
		total := han + latin
		if total < 4 {
			return ""
		}
		if han > 0 {
			if cantonese >= 2 {
				return LangCantonese
			}
			if han*2 >= latin {
				return LangChinese
			}
			return LangEnglish
		}
		if latin >= 4 {
			return LangEnglish
		}
		return ""
	}
	if han > 0 {
		if cantonese >= 2 {
			return LangCantonese
		}
		return LangChinese
	}
	if latin >= 2 {
		return LangEnglish
	}
	return ""
}
