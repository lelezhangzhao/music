package library

import (
	"encoding/json"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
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

// placeholderLyricsLen 是歌词服务占位/广告文本的最大紧凑长度。
// 真实歌词里偶尔也会出现「未经许可」「QQ:」等版权/署名行，因此只有整体很短
// 且命中占位词时才整条丢弃。
const placeholderLyricsLen = 80

var (
	rePureMusic = regexp.MustCompile(`(?i)(纯音乐|純音樂|轻音乐|輕音樂|钢琴曲|鋼琴曲|胎教|白噪音|助眠|催眠曲|背景音乐|背景音樂)`)

	// rePureLabel 匹配源站元数据里表示纯音乐的措词。「轻音乐」当作纯音乐的
	// 一种口径，归入统一的「纯音乐」语种桶，不再新增语种取值。
	rePureLabel = regexp.MustCompile(`纯音乐|純音樂|轻音乐|輕音樂`)

	// reLyricsJunk 匹配歌词服务用占位/广告文本代替真实歌词的情况，例如
	// 「此歌曲为没有填词的纯音乐，请您欣赏」「【熊猫无损音乐www.xmwav.net】
	// 更多打包资源下载」「公众号 音影社」。这类文本不能作为语种证据。
	reLyricsJunk = regexp.MustCompile(`(?i)` +
		`没有填词|沒有填詞|此歌曲为|此歌曲為|此音乐为|此音樂為|该歌曲为|該歌曲為|该音乐为|該音樂為|` +
		`请您欣赏|請您欣賞|请欣赏|請欣賞|打包资源|資源下載|资源下载|公众号|微信公众号|` +
		`未经许可|未經許可|未经著作权人|未經著作權人|不得翻唱|instrumental`)

	// reLyricsPure 识别占位文本里声称曲目是纯音乐/伴奏的措词。
	reLyricsPure = regexp.MustCompile(`(?i)纯音乐|純音樂|轻音乐|輕音樂|伴奏|instrumental`)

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

	// 标题里的「中文版/国语版/中文填词版」等版本标记优先判为华语，
	// 即便标题同时带有韩文/日文原名（如「我依然很好（中文填词版）여전히 난 괜찮다」）。
	reChineseVersion = regexp.MustCompile(`(?i)中文版|中文填词|國語版|国语版|普通话版|华语版|chinese\s*(?:version|ver)|mandarin\s*(?:version|ver)`)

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
	case "纯音乐", "純音樂", "轻音乐", "輕音樂":
		// 「轻音乐」不是独立语种，归入「纯音乐」桶，保持语种枚举稳定。
		return LangPure
	default:
		return s
	}
}

// langFromLyrics detects the language of a lyrics record stored in SQLite.
// 占位/广告文本（如「此歌曲为没有填词的纯音乐，请您欣赏」）不是真实歌词，
// 不能作为语种证据：若它声称是纯音乐则返回纯音乐，否则返回空（不参与判定）。
func langFromLyrics(status, linesJSON string) string {
	switch strings.TrimSpace(status) {
	case "instrumental":
		return LangPure
	case "ok":
	default:
		return ""
	}
	text, ok := lyricsText(linesJSON)
	if !ok {
		return ""
	}
	if isPlaceholderLyrics(text) {
		if reLyricsPure.MatchString(text) {
			return LangPure
		}
		return ""
	}
	return detectScriptLang(text, true)
}

// lyricsText flattens the stored JSON lines into plain text.
func lyricsText(linesJSON string) (string, bool) {
	if strings.TrimSpace(linesJSON) == "" {
		return "", false
	}
	var lines []lyricsLine
	if err := json.Unmarshal([]byte(linesJSON), &lines); err != nil {
		return "", false
	}
	var b strings.Builder
	for _, ln := range lines {
		b.WriteString(ln.Text)
		b.WriteByte('\n')
	}
	return b.String(), true
}

// isPlaceholderLyrics reports whether the text is a provider placeholder/promo
// instead of real lyrics: 短文本且命中占位词。
func isPlaceholderLyrics(text string) bool {
	compact := compactText(text)
	if compact == "" || utf8.RuneCountInString(compact) > placeholderLyricsLen {
		return false
	}
	return reLyricsJunk.MatchString(compact)
}

// compactText removes whitespace and NUL padding so placeholder checks are not
// broken by 「此歌曲为 没有填词的纯音乐」 style spacing.
func compactText(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r == '\x00' || unicode.IsSpace(r) {
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

// isPureLabel reports whether a category/artist/lang value states pure music.
func isPureLabel(s string) bool {
	return s != "" && rePureLabel.MatchString(s)
}

func isPureMusic(title, artist, album, genre, category string) bool {
	if isPureLabel(category) || isPureLabel(artist) {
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
	if reChineseVersion.MatchString(title) {
		return LangChinese
	}
	// 非华语的语种关键词除标题外也参考专辑/流派/歌手（如「英语听力」
	// 「日语怀旧金曲」合集）；华语关键词只认标题，避免被专辑名（「跨年演
	// 唱会2013-2014 华语篇」「热门华语262」）或歌手占位名（「华语群星」）
	// 把韩语、粤语歌误判成华语。
	hintText := strings.Join([]string{title, album, genre, artist}, " ")
	for _, p := range explicitLangPatterns {
		if p.lang == LangChinese {
			continue
		}
		if p.re.MatchString(hintText) {
			return p.lang
		}
	}
	for _, p := range explicitLangPatterns {
		if p.lang == LangChinese && p.re.MatchString(title) {
			return p.lang
		}
	}
	coreMeta := strings.Join([]string{title, artist}, " ")
	if l := detectStrongScript(coreMeta); l != "" {
		return l
	}
	// 专辑名里的假名/韩文仍是可靠证据（如日韩合集目录下的歌曲）。
	if l := detectStrongScript(album); l != "" {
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
	case LangPure:
		// 源站语种列明确标「纯音乐」（Bandari、Secret Garden 等）时信任它，
		// 不再因为专辑/演奏者里的汉字或拉丁标题被改成华语/英语。
		return LangPure
	}
	// 52ape 等源站会把 K-pop 的中文译名歌曲标成华语（如「如果 - 金泰妍」
	// 「少年呀 - BIGBANG」）；歌手命中已知韩语艺人时按韩语处理。
	if detectKoreanArtist(artist) {
		return LangKorean
	}
	// 源站明确标注「英语」且标题是纯拉丁文时尊重源站（如「Big girl -
	// 尚雯婕」这类中文歌手唱的英文歌），避免被歌手名里的汉字改判成华语。
	if site == LangEnglish && latinTitle(title) {
		return LangEnglish
	}
	// 弱脚本判定只看标题+歌手：专辑名里出现一个汉字（如 BTS 专辑
	// "LOVE YOURSELF 承 'Her'"）不应把英文/日韩歌曲洗成华语。
	if l := detectScriptLang(coreMeta, false); l != "" {
		return l
	}
	if site != "" {
		return site
	}
	return LangUnknown
}

// latinTitle reports whether the title alone reads as English text: 无汉字/
// 假名/谚文且至少两个拉丁字母。
func latinTitle(title string) bool {
	if strings.TrimSpace(title) == "" || containsHan(title) || detectStrongScript(title) != "" {
		return false
	}
	return detectScriptLang(title, false) == LangEnglish
}

// koreanArtistNameList 记录曲库中常见的韩国歌手/组合（中文译名与拉丁名）。
// 仅用于纠正源站把 K-pop 歌曲误标为华语的情况，不包含有歧义的通用名
// （如「太阳」「Rain」「KAI」），避免误伤华语歌曲。
var koreanArtistNameList = []string{
	// 组合/乐队
	"BIGBANG", "EXO", "BTS", "防弹少年团", "SHINee", "少女时代", "少女時代", "SNSD", "Girls' Generation",
	"Super Junior", "SUPER JUNIOR", "FTISLAND", "CNBLUE", "T-ara", "KARA", "2NE1", "Wonder Girls",
	"f(x)", "Red Velvet", "GOT7", "Stray Kids", "MONSTA X", "ATEEZ", "ITZY", "(G)I-DLE",
	"Apink", "Girl's Day", "东方神起", "東方神起", "JYJ", "N.Flying", "WINNER", "iKON", "MAMAMOO",
	"VIXX", "BTOB", "B.A.P", "INFINITE", "Highlight", "BEAST", "Rainbow", "After School",
	"4Minute", "miss A", "SISTAR", "Secret", "B1A4", "Nine Muses", "Golden Child", "ENHYPEN",
	"SF9", "PENTAGON", "CRAVITY", "AB6IX", "CIX", "TXT", "TOMORROW X TOGETHER", "TREASURE",
	"THE BOYZ", "UP10TION", "BLACKPINK", "TWICE", "aespa", "NewJeans", "New Jeans", "IVE",
	"LE SSERAFIM", "SEVENTEEN", "NCT", "NCT 127", "NCT DREAM", "WayV", "Kep1er", "NMIXX",
	"BABYMONSTER", "RIIZE", "ZEROBASEONE", "Koyote", "高耀太", "水晶男孩", "神话", "Shinhwa",
	"Epik High", "LeeSSang", "Brown Eyed Soul", "Urban Zakapa", "Vanilla Acoustic", "EXID", "NUEST",
	"Wanna One", "IZ*ONE", "fromis_9", "MOMOLAND", "Lovelyz", "Oh My Girl", "The Quiett", "Swings",
	"Paloalto", "Nell", "SE7EN", "K.Will", "Ailee", "Heize", "Chungha", "2PM", "2AM", "G.O.D",
	"1TYM", "DJ DOC", "Clazziquai", "Jaurim",
	// 个人
	"泰妍", "太妍", "金泰妍", "Taeyeon", "TAEYEON", "Tiffany(少女时代)", "Tiffany(少女時代)",
	"徐贤", "徐賢", "Jessica", "郑秀妍", "鄭秀妍", "权志龙", "權志龍", "G-Dragon", "GDragon",
	"TAEYANG", "李孝利", "IU", "李知恩", "李准基", "이준기", "具荷拉", "泫雅", "金泫雅", "Hyuna",
	"宣美", "Sunmi", "Zico", "PSY", "鸟叔", "白智英", "金钟国", "宝儿", "BoA", "金在中",
	"金俊秀", "朴有天", "安七炫", "Kangta", "伯贤", "Baekhyun", "艺声", "Yesung", "李洪基",
	"郭真言", "李玟雨", "全秀妍", "金娜英", "方俊锡", "韩国群星", "Korea Various Artists", "김현아",
}

var koreanArtistNames = func() map[string]bool {
	out := make(map[string]bool, len(koreanArtistNameList))
	for _, name := range koreanArtistNameList {
		out[normalizeArtistKey(name)] = true
	}
	return out
}()

func normalizeArtistKey(s string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(s)) {
		switch r {
		case ' ', '\t', '.', '·', '・', '-', '_', '(', ')', '（', '）', '/':
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

func containsHan(s string) bool {
	for _, r := range s {
		if unicode.Is(unicode.Han, r) {
			return true
		}
	}
	return false
}

// detectKoreanArtist reports whether the artist string is a known Korean act.
// For collaborations, a non-listed part containing Han characters (e.g. a
// Chinese singer in "林俊杰 / 金钟国") keeps the track out of the Korean bucket.
func detectKoreanArtist(artist string) bool {
	parts := splitArtists(artist)
	if len(parts) == 0 {
		return false
	}
	hit := false
	for _, part := range parts {
		if koreanArtistNames[normalizeArtistKey(part)] {
			hit = true
			continue
		}
		if containsHan(part) {
			return false
		}
	}
	return hit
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
