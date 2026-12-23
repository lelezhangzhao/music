package library

import "testing"

func hasTag(tags []string, want string) bool {
	for _, t := range tags {
		if t == want {
			return true
		}
	}
	return false
}

func TestDeriveTagsContentTypes(t *testing.T) {
	cases := []struct {
		name                       string
		title, artist, album       string
		genre, category, lang, rel string
		want                       []string
		deny                       []string
	}{
		{
			name:  "english kids explicit title",
			title: "ABC Song 英语儿歌",
			rel:   "66206_ABC Song.mp3",
			want:  []string{TagEnglishKids},
			deny:  []string{TagEnglishLearn, TagKidsSong},
		},
		{
			name:   "english kids brand artist",
			title:  "Twinkle Twinkle Little Star",
			artist: "Super Simple Songs",
			rel:    "60001_star.mp3",
			want:   []string{TagEnglishKids},
			deny:   []string{TagEnglishLearn},
		},
		{
			name:  "english kids folder signal",
			title: "Hello",
			rel:   "60002_英语启蒙/Hello.mp3",
			want:  []string{TagEnglishKids},
		},
		{
			name:  "english learning not kids",
			title: "托福听力练习",
			rel:   "60003_托福听力.mp3",
			want:  []string{TagEnglishLearn},
			deny:  []string{TagEnglishKids},
		},
		{
			name:  "new concept english",
			title: "Lesson 1 New Concept English",
			album: "新概念英语第一册",
			rel:   "60004_Lesson1.mp3",
			want:  []string{TagEnglishLearn},
		},
		{
			name:   "kids album metadata",
			title:  "两只老虎",
			artist: "贝乐虎",
			album:  "贝乐虎儿歌精选",
			rel:    "60005_两只老虎.mp3",
			want:   []string{TagKidsSong},
			deny:   []string{TagEnglishKids},
		},
		{
			name:   "kids title phrasing",
			title:  "儿童歌曲串烧",
			artist: "群星",
			rel:    "60006_儿童歌曲串烧.mp3",
			want:   []string{TagKidsSong},
		},
		{
			name:   "adult pop song named 儿歌 not tagged",
			title:  "儿歌",
			artist: "徐佳莹",
			album:  "心里学",
			rel:    "52368_徐佳莹 - 儿歌.flac",
			want:   nil,
			deny:   []string{TagKidsSong},
		},
		{
			name:   "male song rejected",
			title:  "男儿歌",
			artist: "时代少年团",
			rel:    "60007_时代少年团 - 男儿歌.flac",
			want:   nil,
			deny:   []string{TagKidsSong},
		},
		{
			name:   "adult denylist",
			title:  "走路新郎哥 儿歌",
			artist: "儿歌",
			rel:    "60008_走路新郎哥.mp3",
			want:   nil,
			deny:   []string{TagKidsSong},
		},
		{
			name:   "generic english pop not kids",
			title:  "Love Story (英文版)",
			artist: "Taylor Swift",
			lang:   LangEnglish,
			rel:    "60009_Love Story.mp3",
			want:   nil,
			deny:   []string{TagEnglishKids, TagEnglishLearn},
		},
		{
			name:   "whiskey lullaby not kids",
			title:  "Whiskey Lullaby",
			artist: "Brad Paisley",
			genre:  "Country",
			lang:   LangEnglish,
			rel:    "60010_Whiskey Lullaby.mp3",
			want:   nil,
			deny:   []string{TagEnglishKids},
		},
		{
			name:   "rock kids not kids",
			title:  "Rock Kids",
			artist: "Various Artists",
			lang:   LangEnglish,
			rel:    "60011_Rock Kids.mp3",
			want:   nil,
			deny:   []string{TagEnglishKids, TagKidsSong},
		},
		{
			name:   "audio story",
			title:  "晚安妈妈睡前故事",
			artist: "晚安妈妈",
			rel:    "60012_晚安妈妈/睡前故事.mp3",
			want:   []string{TagAudioStory},
			deny:   []string{TagKidsSong},
		},
		{
			name:   "audio story ost excluded",
			title:  "睡前故事 (电视剧原声带主题曲)",
			artist: "某歌手",
			album:  "电视剧原声带",
			rel:    "60013_睡前故事.mp3",
			want:   nil,
			deny:   []string{TagAudioStory},
		},
		{
			name:   "pop album named 童话故事 not story",
			title:  "gogomusic的童话故事",
			artist: "gogomusic",
			album:  "gogomusic的童话故事",
			rel:    "60014_gogomusic的童话故事.mp3",
			want:   nil,
			deny:   []string{TagAudioStory},
		},
		{
			name:   "existing scene tags preserved",
			title:  "海阔天空 (Live)",
			artist: "Beyond",
			rel:    "60015_Beyond - 海阔天空 (Live).flac",
			want:   []string{"现场"},
		},
		{
			name:     "pure music preserved",
			title:    "卡农",
			artist:   "纯音乐",
			category: "纯音乐",
			lang:     LangPure,
			rel:      "60016_卡农.mp3",
			want:     []string{"纯音乐"},
			deny:     []string{TagLightMusic},
		},
		{
			name:     "light music artist adds sub tag",
			title:    "清晨的微光",
			artist:   "轻音乐",
			category: "纯音乐",
			lang:     LangPure,
			rel:      "60017_清晨的微光.mp3",
			want:     []string{TagPureMusic, TagLightMusic},
		},
		{
			name:   "light music in title",
			title:  "轻音乐 - 钢琴曲",
			artist: "群星",
			lang:   LangPure,
			rel:    "60018_轻音乐.mp3",
			want:   []string{TagPureMusic, TagLightMusic},
		},
		{
			name:   "english light music genre",
			title:  "Relaxing Piano",
			artist: "Bandari",
			genre:  "Light Music",
			lang:   LangPure,
			rel:    "60019_Relaxing Piano.mp3",
			want:   []string{TagPureMusic, TagLightMusic},
		},
		{
			name:   "pop song not tagged light music",
			title:  "Love Story",
			artist: "Taylor Swift",
			lang:   LangEnglish,
			rel:    "60020_Love Story.mp3",
			deny:   []string{TagPureMusic, TagLightMusic},
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := deriveTags(c.title, c.artist, c.album, c.genre, c.category, c.lang, c.rel)
			for _, w := range c.want {
				if !hasTag(got, w) {
					t.Errorf("deriveTags=%v, want tag %q", got, w)
				}
			}
			for _, d := range c.deny {
				if hasTag(got, d) {
					t.Errorf("deriveTags=%v, should not contain %q", got, d)
				}
			}
		})
	}
}
