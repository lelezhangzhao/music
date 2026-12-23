package library

import (
	"path"
	"regexp"
	"strings"
)

const (
	TagEnglishKids  = "英语启蒙"
	TagEnglishLearn = "英语学习"
	TagKidsSong     = "儿歌"
	TagAudioStory   = "有声故事"
	TagPureMusic    = "纯音乐"
	// TagLightMusic 是「纯音乐」下的细分标签：源数据里明写「轻音乐」时额外
	// 打上，不影响语种（仍归 LangPure）与「纯音乐」标签。
	TagLightMusic = "轻音乐"
)

var (
	// reLightMusic 匹配轻音乐措词（中英文常见写法）。只在已判定为纯音乐的
	// 曲目上使用，避免把普通流行曲误标。
	reLightMusic = regexp.MustCompile(`(?i)轻音乐|輕音樂|light\s*music`)

	// reEnglishKids matches explicit English-enlightenment/en-child audio signals.
	// Keep patterns specific: generic "英文歌"/"英文版" are ordinary pop songs.
	reEnglishKids = regexp.MustCompile(`(?i)` +
		`英语儿歌|英文儿歌|英语童谣|英文童谣|英语启蒙|英文启蒙|英语早教|英文早教|` +
		`学龄前英语|幼儿英语|儿童英语|少儿英语|亲子英语|宝宝英语|` +
		`英语磨耳朵|英文磨耳朵|英文儿歌磨耳朵|学唱英文歌|英语、国语对着唱|` +
		`基础英语|字母歌|ABC\s*Song|ABC字母|ABC\s*MOUSE|Alphabet\s*Song|` +
		`自然拼读|\bphonics\b|英文绘本|英语绘本|英文故事|英语故事|英文童话|英语童话|` +
		`英文分级阅读|英语分级阅读|牛津树|海尼曼|红火箭|廖彩杏|汪培珽|RAZ\s*分级|` +
		`鹅妈妈童谣|Mother\s+Goose|` +
		`Super\s+Simple\s+Songs|Cocomelon|Pinkfong|Little\s+Baby\s+Bum|` +
		`Nursery\s+Rhyme\s+Friends|ABCmouse|Wee\s+Sing|The\s+Kiboomers|Susie\s+Tallman|` +
		`Mother\s+Goose\s+Club|Dave\s+and\s+Ava|ChuChu\s+TV|Bounce\s+Patrol|` +
		`The\s+Singing\s+Walrus|Maple\s+Leaf\s+Learning|Jack\s+Hartmann|` +
		`欧拉儿歌|乐乐多语|贝乐虎英文|宝宝巴士英文|经典英文儿歌|英文儿歌精选|英文儿歌磨耳朵|` +
		`150\s+Toddler\s+Tunes|Nursery\s+Rhymes?\s+for\s+Kids|Children'?s\s+Songs|` +
		`Lullaby\s+Themes\s+for\s+Sleepy\s+Dreams|Children'?s\s+Christmas\s+Favorites|` +
		`English\s+(?:Songs?|for\s+Kids|Kids|Learning|Listening|Phonics|Class|Lesson)|Learn\s+English`)

	// reEnglishLearn matches general English learning/listening material.
	reEnglishLearn = regexp.MustCompile(`(?i)` +
		`英语听力|英文听力|托福听力|雅思听力|新概念英语|考研英语|商务英语|情景商务英语|` +
		`英语口语|英语词汇|英语单词|背单词|英语语法|英语阅读|英语作文|四六级|` +
		`VOA.{0,4}英语|BBC.{0,4}英语|英语900句|走遍美国|赖世雄|新东方英语|RAZ\s*分级`)

	// reKidsSongs matches children's-song metadata (artist/album/folder).
	reKidsSongs = regexp.MustCompile(`(?i)` +
		`儿歌|童谣|儿童歌曲|少儿歌曲|幼儿歌曲|儿童音乐|童歌|贝乐虎|贝瓦儿歌|巧虎|小蓓蕾|` +
		`宝宝巴士(?:中文|英文)?儿歌|巴塔木儿歌|海底小纵队儿歌|幼米儿歌|可一儿歌|蓝迪儿歌|` +
		`儿歌宝贝|嘉芙姐姐|兔小贝|酷我儿童|开心儿歌|童年.{0,2}歌谣|亲子儿歌|` +
		`幼儿园早操|幼儿唱游|幼儿律动|儿童早教`)

	reKidsDeny = regexp.MustCompile(`(?i)成人儿歌|男儿歌|走路新郎哥`)

	// reKidsTitle matches kid-specific title phrasing without catching pop songs
	// simply named "儿歌" (e.g. 徐佳莹/梁静茹) or "男儿歌".
	reKidsTitle = regexp.MustCompile(`(?i)` +
		`(?:幼儿|儿童|少儿|早教|启蒙|经典|亲子|贝乐虎|贝瓦|儿歌多多|小蓓蕾|宝宝巴士|巧虎|童趣|童歌).{0,6}(?:儿歌|童谣)|` +
		`(?:幼儿|儿童|少儿|早教|启蒙|亲子).{0,4}歌曲|` +
		`(?:儿歌|童谣).{0,2}(?:合集|大全|精选|连播|串烧|版)|儿歌[:：]|童谣[:：]`)

	// reAudioStory matches stories/audiobooks/评书 and similar non-song audio.
	reAudioStory = regexp.MustCompile(`(?i)` +
		`睡前.{0,4}故事|儿童故事|绘本故事|亲子故事|故事乐园|故事大全|故事广播|故事频道|` +
		`有声故事|有声书|评书|安徒生童话|格林童话|童话哄睡|晚安妈妈|阅耳亲子故事|秋舒有声|` +
		`单田芳|袁阔成|奇妙故事广播站|鱼小鱼姐姐故事乐园|奶龙幼儿园大作战|睡前故事-晚安宝贝|` +
		`经典童话故事|儿童童话故事|睡前童话故事|亲子童话故事`)

	// reSongHint filters out theme songs/OSTs that mention 广播剧/童话故事.
	reSongHint = regexp.MustCompile(`(?i)主题曲|歌曲|原声|OST|片尾曲|片头曲|插曲|\bED\b|\bBGM\b|音乐剧|演唱会`)
)

// deriveTags produces system version/scene tags and rule-based content-type
// tags from title/artist/album/genre/category/lang and the relative path.
func deriveTags(title, artist, album, genre, category, lang, rel string) []string {
	text := strings.TrimSpace(title)
	if text == "" && category == "" && lang == "" && artist == "" && album == "" && rel == "" {
		return nil
	}
	tags := make([]string, 0, 8)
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
	pure := isPureLabel(category) || isPureLabel(lang) || rePure.MatchString(text)
	if pure {
		add(TagPureMusic)
		// 轻音乐是纯音乐下的细分标签，只在源数据明写「轻音乐」时附加。
		if reLightMusic.MatchString(strings.Join([]string{title, artist, album, genre, category, lang}, " ")) {
			add(TagLightMusic)
		}
	}
	if reDuet.MatchString(text) {
		add("合唱")
	}
	if reClip.MatchString(text) {
		add("片段")
	}

	rel = strings.ReplaceAll(rel, "\\", "/")
	base := path.Base(rel)
	if base == "." {
		base = ""
	}
	folder := path.Dir(rel)
	if folder == "." || folder == "/" {
		folder = ""
	}

	fullText := strings.Join([]string{title, artist, album, genre, base, folder}, " | ")
	switch {
	case reEnglishKids.MatchString(fullText):
		add(TagEnglishKids)
	case reEnglishLearn.MatchString(fullText):
		add(TagEnglishLearn)
	}

	kidsMeta := strings.Join([]string{artist, album, folder}, " | ")
	kids := reKidsSongs.MatchString(kidsMeta) || reKidsTitle.MatchString(title)
	if kids && reKidsDeny.MatchString(strings.Join([]string{title, artist, album}, " | ")) {
		kids = false
	}
	if kids {
		add(TagKidsSong)
	}

	storyText := strings.Join([]string{title, artist, album, base, folder}, " | ")
	story := reAudioStory.MatchString(storyText)
	if story && reSongHint.MatchString(strings.Join([]string{title, album}, " | ")) {
		story = false
	}
	if story {
		add(TagAudioStory)
	}

	if len(tags) == 0 {
		return nil
	}
	return tags
}
