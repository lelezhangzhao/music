package recommend

import (
	"fmt"
	"math"
	"reflect"
	"strings"
	"testing"

	"music-server/internal/store"
)

func makePool(n int) []store.Track {
	pool := make([]store.Track, 0, n)
	for i := 0; i < n; i++ {
		artist := fmt.Sprintf("Artist %d", i)
		pool = append(pool, store.Track{
			ID:       fmt.Sprintf("id-%03d", i),
			Title:    fmt.Sprintf("Title %d", i),
			Artist:   artist,
			Lang:     "zh",
			Category: "cat",
			Genre:    "pop",
			Year:     2000,
			Artists:  []string{artist},
			Tags:     []string{"tag-a"},
		})
	}
	return pool
}

func idsOf(tracks []store.Track) []string {
	out := make([]string, len(tracks))
	for i, tr := range tracks {
		out[i] = tr.ID
	}
	return out
}

func assertUniqueIDs(t *testing.T, tracks []store.Track) {
	t.Helper()
	seen := make(map[string]bool, len(tracks))
	for _, tr := range tracks {
		if seen[tr.ID] {
			t.Fatalf("duplicate id %q in result", tr.ID)
		}
		seen[tr.ID] = true
	}
}

func containsID(ids []string, target string) bool {
	for _, id := range ids {
		if id == target {
			return true
		}
	}
	return false
}

func assertNonNilMaps(t *testing.T, p Profile) {
	t.Helper()
	dims := map[string]map[string]float64{
		"langs":      p.Langs,
		"categories": p.Categories,
		"genres":     p.Genres,
		"tags":       p.Tags,
		"artists":    p.Artists,
		"decades":    p.Decades,
	}
	for name, m := range dims {
		if m == nil {
			t.Fatalf("dimension %s is nil, want non-nil map", name)
		}
	}
}

func TestStableHash(t *testing.T) {
	cases := []struct {
		in   string
		want uint64
	}{
		{"", 0xcbf29ce484222325}, // FNV-1a 64 offset basis
		{"a", 0xaf63dc4c8601ec8c},
		{"abc", 0xe71fa2190541574b},
	}
	for _, tc := range cases {
		if got := stableHash(tc.in); got != tc.want {
			t.Fatalf("stableHash(%q) = %#x, want %#x", tc.in, got, tc.want)
		}
	}
}

func TestDecadeOf(t *testing.T) {
	cases := []struct {
		year int
		want string
	}{
		{-1, ""},
		{0, ""},
		{1899, ""},
		{1900, "1900"},
		{1999, "1990"},
		{2005, "2000"},
		{2024, "2020"},
	}
	for _, tc := range cases {
		if got := decadeOf(tc.year); got != tc.want {
			t.Fatalf("decadeOf(%d) = %q, want %q", tc.year, got, tc.want)
		}
	}
}

func TestArtistKeys(t *testing.T) {
	cases := []struct {
		name  string
		track store.Track
		want  []string
	}{
		{"artists trimmed, blank dropped, dedupe keeps first", store.Track{Artist: "ignored", Artists: []string{" A ", "", "  ", "B", "A", "B"}}, []string{"A", "B"}},
		{"empty artists falls back to artist", store.Track{Artist: " 周杰伦 "}, []string{"周杰伦"}},
		{"blank artists fall back to artist", store.Track{Artist: "Fallback", Artists: []string{" ", ""}}, []string{"Fallback"}},
		{"all blank returns nil", store.Track{Artist: "  ", Artists: []string{" "}}, nil},
		{"empty returns nil", store.Track{}, nil},
	}
	for _, tc := range cases {
		if got := artistKeys(tc.track); !reflect.DeepEqual(got, tc.want) {
			t.Fatalf("%s: artistKeys = %#v, want %#v", tc.name, got, tc.want)
		}
	}
}

func TestTagKeys(t *testing.T) {
	cases := []struct {
		name  string
		track store.Track
		want  []string
	}{
		{"tags union userTags dedupe", store.Track{Tags: []string{"a", " b ", "a"}, UserTags: []string{"b", "c", " ", "c"}}, []string{"a", "b", "c"}},
		{"user tag only", store.Track{UserTags: []string{"x"}}, []string{"x"}},
		{"trim duplicate inside tags", store.Track{Tags: []string{" a ", "a"}}, []string{"a"}},
		{"empty returns nil", store.Track{Tags: []string{" "}}, nil},
		{"zero returns nil", store.Track{}, nil},
	}
	for _, tc := range cases {
		if got := tagKeys(tc.track); !reflect.DeepEqual(got, tc.want) {
			t.Fatalf("%s: tagKeys = %#v, want %#v", tc.name, got, tc.want)
		}
	}
}

func TestScoreDimensions(t *testing.T) {
	p := Profile{
		Langs:      map[string]float64{"zh": 1},
		Categories: map[string]float64{"cat": 2},
		Genres:     map[string]float64{"pop": 3},
		Tags:       map[string]float64{"t1": 4, "t2": 5, "t3": 6},
		Artists:    map[string]float64{"A": 6, "B": 7, "OnlyArtist": 9},
		Decades:    map[string]float64{"2000": 8, "1990": 10},
	}

	// 各维度查表 + 标量字段 TrimSpace + tags∪userTags 去重（t2 只计一次）+ 多歌手各计一次。
	track := store.Track{
		Lang:     " zh ",
		Category: " cat ",
		Genre:    "\tpop ",
		Tags:     []string{"t1", " t2 ", "t1"},
		UserTags: []string{"t2", "t3"},
		Artists:  []string{"A", " B ", "A"},
		Artist:   "ignored",
		Year:     2005,
	}
	// 1 + 2 + 3 + (4+5+6) + (6+7) + 8 = 42
	if got := Score(track, p); got != 42 {
		t.Fatalf("Score = %v, want 42", got)
	}

	// artists 为空/空白时回退到 t.Artist（TrimSpace）。
	fallback := store.Track{Artist: " OnlyArtist ", Artists: []string{"  ", ""}}
	if got := Score(fallback, p); got != 9 {
		t.Fatalf("fallback artist Score = %v, want 9", got)
	}

	// year < 1900 不计 decade。
	if got := Score(store.Track{Year: 1899}, Profile{Decades: map[string]float64{"1890": 5, "1800": 5}}); got != 0 {
		t.Fatalf("year<1900 Score = %v, want 0", got)
	}
	if got := Score(store.Track{Year: 0}, Profile{Decades: map[string]float64{"0": 5}}); got != 0 {
		t.Fatalf("year=0 Score = %v, want 0", got)
	}
	if got := Score(store.Track{Year: 1999}, p); got != 10 {
		t.Fatalf("decade 1990 Score = %v, want 10", got)
	}

	// 缺 key 记 0。
	noMatch := store.Track{Lang: "en", Category: "x", Genre: "y", Year: 2000, Tags: []string{"zz"}, Artists: []string{"zz"}}
	if got := Score(noMatch, p); got != 8 {
		t.Fatalf("only decade match Score = %v, want 8", got)
	}
	if got := Score(track, Profile{}); got != 0 {
		t.Fatalf("nil profile Score = %v, want 0", got)
	}
}

func TestProfileEmptyAndSanitized(t *testing.T) {
	var zero Profile
	if !zero.Empty() {
		t.Fatal("zero profile should be empty")
	}
	zeroSanitized := zero.Sanitized(200)
	assertNonNilMaps(t, zeroSanitized)
	if !zeroSanitized.Empty() {
		t.Fatal("sanitized zero profile should be empty")
	}

	// 仅含 <= 0 / NaN / ±Inf 的画像视为空（空白 key 的清洗在 Sanitized 中做）。
	invalid := Profile{
		Langs:      map[string]float64{"zh": 0, "en": -1, "nan": math.NaN(), "pinf": math.Inf(1), "ninf": math.Inf(-1), " ": 0},
		Categories: map[string]float64{"cat": -0.5},
		Genres:     map[string]float64{"": 0},
		Tags:       map[string]float64{"tag": math.NaN(), "inf": math.Inf(1)},
		Artists:    map[string]float64{"artist": 0},
		Decades:    map[string]float64{"2000": math.Inf(-1)},
	}
	if !invalid.Empty() {
		t.Fatal("profile with only invalid weights should be empty")
	}
	cleaned := invalid.Sanitized(200)
	assertNonNilMaps(t, cleaned)
	if !cleaned.Empty() {
		t.Fatal("sanitized invalid profile should be empty")
	}
	for name, dim := range map[string]map[string]float64{
		"langs": cleaned.Langs, "categories": cleaned.Categories, "genres": cleaned.Genres,
		"tags": cleaned.Tags, "artists": cleaned.Artists, "decades": cleaned.Decades,
	} {
		if len(dim) != 0 {
			t.Fatalf("cleaned %s = %+v, want empty", name, dim)
		}
	}

	// 空白 key 即使值为正：Empty 只看值（>0 且有限），Sanitized 则丢弃这些 key。
	blankKeys := Profile{
		Langs:      map[string]float64{" ": 5, "\t\n": 7},
		Categories: map[string]float64{"": 1},
	}
	if blankKeys.Empty() {
		t.Fatal("Empty is value-based: positive weights under blank keys are still positive")
	}
	blankCleaned := blankKeys.Sanitized(200)
	assertNonNilMaps(t, blankCleaned)
	if !blankCleaned.Empty() || len(blankCleaned.Langs) != 0 || len(blankCleaned.Categories) != 0 {
		t.Fatalf("blank keys should be dropped by Sanitized: %#v", blankCleaned)
	}

	// Sanitized：丢空 key / <=0 / NaN / ±Inf，保留正值；
	input := Profile{
		Langs: map[string]float64{
			"zh": 2, "  ": 9, "\t\n": 3, "zero": 0, "neg": -2,
			"nan": math.NaN(), "pinf": math.Inf(1), "ninf": math.Inf(-1),
		},
		Categories: map[string]float64{"cat": 1.5},
		Genres:     map[string]float64{"pop": 0.25},
		Tags:       map[string]float64{"t1": 4, "t2": 2},
		Artists:    map[string]float64{"A": 3},
		Decades:    map[string]float64{"2000": 0.5},
	}
	if input.Empty() {
		t.Fatal("profile with positive weights should not be empty")
	}
	got := input.Sanitized(200)
	assertNonNilMaps(t, got)
	want := Profile{
		Langs:      map[string]float64{"zh": 2},
		Categories: map[string]float64{"cat": 1.5},
		Genres:     map[string]float64{"pop": 0.25},
		Tags:       map[string]float64{"t1": 4, "t2": 2},
		Artists:    map[string]float64{"A": 3},
		Decades:    map[string]float64{"2000": 0.5},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("Sanitized = %#v, want %#v", got, want)
	}

	// 不修改接收者，且返回的 map 与接收者相互独立。
	if len(input.Langs) != 8 || input.Langs["  "] != 9 || input.Langs["neg"] != -2 || input.Langs["zh"] != 2 {
		t.Fatalf("receiver modified: %+v", input.Langs)
	}
	got.Langs["zh"] = 99
	if input.Langs["zh"] != 2 {
		t.Fatalf("sanitized map aliases receiver: %+v", input.Langs)
	}

	// maxPerDim 截断：按 (值降序, key 升序) 取前 N 项。
	big := make(map[string]float64, 210)
	for i := 0; i < 210; i++ {
		big[fmt.Sprintf("k%03d", i)] = float64(i + 1)
	}
	big["  "] = 9999 // 空白 key 即使值最大也丢弃
	top := (Profile{Langs: big}).Sanitized(200)
	if len(top.Langs) != 200 {
		t.Fatalf("top len = %d, want 200", len(top.Langs))
	}
	if _, ok := top.Langs["k209"]; !ok {
		t.Fatal("expected highest weight k209 kept")
	}
	if _, ok := top.Langs["k010"]; !ok {
		t.Fatal("expected boundary weight k010 kept")
	}
	if _, ok := top.Langs["k009"]; ok {
		t.Fatal("expected lower weight k009 truncated")
	}
	if _, ok := top.Langs["  "]; ok {
		t.Fatal("blank key should be dropped")
	}

	// 同值时 key 升序优先。
	tied := (Profile{Tags: map[string]float64{"b": 2, "a": 2, "c": 1}}).Sanitized(2)
	if !reflect.DeepEqual(tied.Tags, map[string]float64{"a": 2, "b": 2}) {
		t.Fatalf("tie break = %+v, want a,b", tied.Tags)
	}

	// maxPerDim <= 0 → 6 个全空非 nil map。
	for _, maxPerDim := range []int{0, -3} {
		empty := input.Sanitized(maxPerDim)
		assertNonNilMaps(t, empty)
		if len(empty.Langs) != 0 || len(empty.Categories) != 0 || len(empty.Genres) != 0 ||
			len(empty.Tags) != 0 || len(empty.Artists) != 0 || len(empty.Decades) != 0 {
			t.Fatalf("Sanitized(%d) = %#v, want all empty", maxPerDim, empty)
		}
	}
}

func TestPickDeterministicSameSeed(t *testing.T) {
	pool := makePool(80)
	profile := Profile{
		Langs:   map[string]float64{"zh": 1.5},
		Tags:    map[string]float64{"tag-a": 0.5},
		Artists: map[string]float64{"Artist 3": 1},
	}
	exclude := []string{"id-005", "id-017", "id-042"}
	seed := "alice|home-music|2026-12-18"

	first := Pick(pool, profile, exclude, seed, 30)
	second := Pick(pool, profile, exclude, seed, 30)
	if len(first) != 30 {
		t.Fatalf("len = %d, want 30", len(first))
	}
	if !reflect.DeepEqual(first, second) {
		t.Fatalf("same input produced different results:\n%v\n%v", idsOf(first), idsOf(second))
	}
	assertUniqueIDs(t, first)

	// 输出按 (orderHash 升序, id 升序) 打散。
	for i := 1; i < len(first); i++ {
		prev, cur := first[i-1], first[i]
		hp := stableHash(seed + "|order|" + prev.ID)
		hc := stableHash(seed + "|order|" + cur.ID)
		if hp > hc || (hp == hc && prev.ID > cur.ID) {
			t.Fatalf("output not sorted by order hash at %d: %s vs %s", i, prev.ID, cur.ID)
		}
	}
}

func TestPickChangesAcrossDays(t *testing.T) {
	pool := makePool(80)
	profile := Profile{Langs: map[string]float64{"zh": 1}}
	exclude := []string{"id-005", "id-017"}

	day1 := Pick(pool, profile, exclude, "alice|home-music|2026-12-18", 30)
	day2 := Pick(pool, profile, exclude, "alice|home-music|2026-12-19", 30)
	if len(day1) != 30 || len(day2) != 30 {
		t.Fatalf("lens = %d, %d, want 30", len(day1), len(day2))
	}
	if reflect.DeepEqual(idsOf(day1), idsOf(day2)) {
		t.Fatalf("results across days should differ: %v", idsOf(day1))
	}
}

func TestPickExcludesIDs(t *testing.T) {
	pool := makePool(60)
	profile := Profile{
		Langs: map[string]float64{"zh": 1},
		Tags:  map[string]float64{"tag-a": 2},
	}
	exclude := make([]string, 0, 10)
	for i := 0; i < 10; i++ {
		exclude = append(exclude, fmt.Sprintf("id-%03d", i*3))
	}
	result := Pick(pool, profile, exclude, "seed-exclude", 30)
	if len(result) != 30 {
		t.Fatalf("len = %d, want 30", len(result))
	}
	assertUniqueIDs(t, result)
	for _, tr := range result {
		if containsID(exclude, tr.ID) {
			t.Fatalf("excluded id %s appeared in result", tr.ID)
		}
	}
}

func TestPickArtistCap(t *testing.T) {
	buildPool := func() []store.Track {
		pool := make([]store.Track, 0, 40)
		for i := 0; i < 6; i++ {
			pool = append(pool, store.Track{
				ID:      fmt.Sprintf("a-%d", i),
				Title:   "A",
				Artist:  "A",
				Lang:    "zh",
				Artists: []string{"A"},
			})
		}
		for i := 0; i < 34; i++ {
			name := fmt.Sprintf("B%d", i)
			pool = append(pool, store.Track{
				ID:      fmt.Sprintf("b-%02d", i),
				Title:   "B",
				Artist:  name,
				Lang:    "zh",
				Artists: []string{name},
			})
		}
		return pool
	}
	countArtist := func(result []store.Track, want string) int {
		n := 0
		for _, tr := range result {
			for _, a := range artistKeys(tr) {
				if a == want {
					n++
					break
				}
			}
		}
		return n
	}

	profiles := []struct {
		name string
		p    Profile
	}{
		{"cold-start", Profile{}},
		{"profile-hit", Profile{Langs: map[string]float64{"zh": 1}}},
	}
	for _, tc := range profiles {
		result := Pick(buildPool(), tc.p, nil, "seed-cap", 30)
		if len(result) != 30 {
			t.Fatalf("%s: len = %d, want 30", tc.name, len(result))
		}
		assertUniqueIDs(t, result)
		if got := countArtist(result, "A"); got > 2 {
			t.Fatalf("%s: artist A count = %d, want <= 2", tc.name, got)
		}
	}
}

func TestPickArtistCapCountsEveryArtist(t *testing.T) {
	pool := make([]store.Track, 0, 43)
	for i := 0; i < 3; i++ {
		pool = append(pool, store.Track{
			ID:      fmt.Sprintf("ab-%d", i),
			Artist:  "A / B",
			Artists: []string{"A", "B"},
		})
	}
	for i := 0; i < 40; i++ {
		name := fmt.Sprintf("S%d", i)
		pool = append(pool, store.Track{
			ID:      fmt.Sprintf("s-%02d", i),
			Artist:  name,
			Artists: []string{name},
		})
	}
	result := Pick(pool, Profile{}, nil, "seed-multi-artist", 30)
	if len(result) != 30 {
		t.Fatalf("len = %d, want 30", len(result))
	}
	assertUniqueIDs(t, result)
	abCount := 0
	for _, tr := range result {
		if strings.HasPrefix(tr.ID, "ab-") {
			abCount++
		}
	}
	if abCount > 2 {
		t.Fatalf("multi-artist tracks = %d, want <= 2 (each artist cap 2)", abCount)
	}
}

func TestPickSupplementUsesExcludeOrder(t *testing.T) {
	pool := make([]store.Track, 0, 35)
	for i := 0; i < 25; i++ {
		name := fmt.Sprintf("C Artist %d", i)
		pool = append(pool, store.Track{
			ID:      fmt.Sprintf("c-%02d", i),
			Title:   "C",
			Artist:  name,
			Lang:    "zh",
			Artists: []string{name},
		})
	}
	exclude := make([]string, 0, 10)
	for i := 0; i < 10; i++ {
		id := fmt.Sprintf("e-%d", i)
		name := fmt.Sprintf("E Artist %d", i)
		exclude = append(exclude, id)
		pool = append(pool, store.Track{
			ID:      id,
			Title:   "E",
			Artist:  name,
			Lang:    "zh",
			Artists: []string{name},
		})
	}

	profiles := []struct {
		name string
		p    Profile
	}{
		{"cold-start", Profile{}},
		{"profile-hit", Profile{Langs: map[string]float64{"zh": 1}}},
	}
	for _, tc := range profiles {
		result := Pick(pool, tc.p, exclude, "seed-supplement", 30)
		if len(result) != 30 {
			t.Fatalf("%s: len = %d, want 30", tc.name, len(result))
		}
		assertUniqueIDs(t, result)
		got := idsOf(result)
		for i := 0; i < 5; i++ {
			if !containsID(got, exclude[i]) {
				t.Fatalf("%s: exclude[%d] (%s) should be supplemented back: %v", tc.name, i, exclude[i], got)
			}
		}
		for i := 5; i < 10; i++ {
			if containsID(got, exclude[i]) {
				t.Fatalf("%s: exclude[%d] (%s) should not be included: %v", tc.name, i, exclude[i], got)
			}
		}
	}
}

func TestPickSupplementIgnoresArtistCap(t *testing.T) {
	// 候选 2 首 + exclude 5 首全部同一歌手：9① 被歌手上限挡住，9② 忽略上限补足到 7 首。
	pool := make([]store.Track, 0, 7)
	for i := 0; i < 2; i++ {
		pool = append(pool, store.Track{
			ID:      fmt.Sprintf("c-%d", i),
			Artist:  "A",
			Artists: []string{"A"},
		})
	}
	exclude := make([]string, 0, 5)
	for i := 0; i < 5; i++ {
		id := fmt.Sprintf("e-%d", i)
		exclude = append(exclude, id)
		pool = append(pool, store.Track{
			ID:      id,
			Artist:  "A",
			Artists: []string{"A"},
		})
	}
	result := Pick(pool, Profile{}, exclude, "seed-cap-supplement", 7)
	if len(result) != 7 {
		t.Fatalf("len = %d, want 7", len(result))
	}
	assertUniqueIDs(t, result)
}

func TestPickExcludeNormalizationOrder(t *testing.T) {
	// exclude 逐项 TrimSpace、去空、去重并保留首次出现顺序：e1 先于 e0 放回。
	pool := []store.Track{
		{ID: "c", Artist: "C", Artists: []string{"C"}},
		{ID: "e0", Artist: "E0", Artists: []string{"E0"}},
		{ID: "e1", Artist: "E1", Artists: []string{"E1"}},
	}
	exclude := []string{"e1", " e0 ", "e1", "  "}
	result := Pick(pool, Profile{}, exclude, "seed-normalize", 2)
	if len(result) != 2 {
		t.Fatalf("len = %d, want 2", len(result))
	}
	got := idsOf(result)
	if !containsID(got, "e1") {
		t.Fatalf("first exclude e1 should be supplemented first: %v", got)
	}
	if containsID(got, "e0") {
		t.Fatalf("second exclude e0 should not be included when full: %v", got)
	}
}

func TestPickColdStart(t *testing.T) {
	pool := makePool(50)
	seed := "alice|home-music|2026-12-18"

	first := Pick(pool, Profile{}, nil, seed, 30)
	if len(first) != 30 {
		t.Fatalf("len = %d, want 30", len(first))
	}
	second := Pick(pool, Profile{}, nil, seed, 30)
	if !reflect.DeepEqual(idsOf(first), idsOf(second)) {
		t.Fatalf("cold start results differ:\n%v\n%v", idsOf(first), idsOf(second))
	}
	assertUniqueIDs(t, first)
	poolIDs := idsOf(pool)
	for _, tr := range first {
		if !containsID(poolIDs, tr.ID) {
			t.Fatalf("result id %s not from pool", tr.ID)
		}
	}

	// 冷启动 + exclude：长度仍 == min(limit, 池大小)，且按 exclude 旧→新优先放回。
	exclude := make([]string, 0, 30)
	for i := 0; i < 30; i++ {
		exclude = append(exclude, fmt.Sprintf("id-%03d", i))
	}
	withExclude := Pick(pool, Profile{}, exclude, seed, 30)
	if len(withExclude) != 30 { // min(30, 50)
		t.Fatalf("cold start with exclude len = %d, want 30", len(withExclude))
	}
	assertUniqueIDs(t, withExclude)
	withExcludeIDs := idsOf(withExclude)
	for i := 0; i < 10; i++ { // 候选 20 首，需从 exclude 放回 10 首（最旧的 10 个）
		if !containsID(withExcludeIDs, exclude[i]) {
			t.Fatalf("exclude[%d] (%s) should be supplemented back: %v", i, exclude[i], withExcludeIDs)
		}
	}
	for i := 10; i < 30; i++ {
		if containsID(withExcludeIDs, exclude[i]) {
			t.Fatalf("exclude[%d] (%s) should not be included: %v", i, exclude[i], withExcludeIDs)
		}
	}

	// 池 20 + exclude 10 / limit 30 → min(30, 20) == 20。
	smallPool := makePool(20)
	smallExclude := []string{"id-000", "id-001", "id-002", "id-003", "id-004", "id-005", "id-006", "id-007", "id-008", "id-009"}
	small := Pick(smallPool, Profile{}, smallExclude, seed, 30)
	if len(small) != 20 {
		t.Fatalf("len = %d, want min(30, 20) == 20", len(small))
	}
	assertUniqueIDs(t, small)
}

func TestPickProfileHitRatio(t *testing.T) {
	pool := make([]store.Track, 0, 80)
	for i := 0; i < 40; i++ {
		name := fmt.Sprintf("Hit Artist %d", i)
		pool = append(pool, store.Track{
			ID:      fmt.Sprintf("hit-%02d", i),
			Title:   "Hit",
			Artist:  name,
			Lang:    "zh",
			Artists: []string{name},
		})
	}
	for i := 0; i < 40; i++ {
		name := fmt.Sprintf("Miss Artist %d", i)
		pool = append(pool, store.Track{
			ID:      fmt.Sprintf("miss-%02d", i),
			Title:   "Miss",
			Artist:  name,
			Lang:    "en",
			Artists: []string{name},
		})
	}
	p := Profile{Langs: map[string]float64{"zh": 1}}
	result := Pick(pool, p, nil, "seed-hits", 30)
	if len(result) != 30 {
		t.Fatalf("len = %d, want 30", len(result))
	}
	assertUniqueIDs(t, result)
	hits := 0
	for _, tr := range result {
		if Score(tr, p) > 0 {
			hits++
		}
	}
	if hits < 24 {
		t.Fatalf("hits = %d, want >= 24 (limit*4/5)", hits)
	}
}

func TestPickLengthInvariant(t *testing.T) {
	seed := "seed-length"

	// limit <= 0 → 非 nil 空切片。
	for _, limit := range []int{0, -1, -100} {
		got := Pick(makePool(10), Profile{}, nil, seed, limit)
		if got == nil || len(got) != 0 {
			t.Fatalf("limit=%d: got %#v, want non-nil empty slice", limit, got)
		}
	}

	// 空池 / nil 池 → 非 nil 空切片。
	for _, pool := range [][]store.Track{nil, {}} {
		got := Pick(pool, Profile{Langs: map[string]float64{"zh": 1}}, nil, seed, 30)
		if got == nil || len(got) != 0 {
			t.Fatalf("empty pool: got %#v, want non-nil empty slice", got)
		}
	}

	// 池 10 / limit 30 → 返回 10。
	small := Pick(makePool(10), Profile{}, nil, seed, 30)
	if len(small) != 10 {
		t.Fatalf("len = %d, want 10", len(small))
	}
	assertUniqueIDs(t, small)

	// pool 按 ID 去重（保留首次出现）后长度 = min(limit, 去重数)。
	dup := []store.Track{
		{ID: "x", Title: "first", Artist: "A", Artists: []string{"A"}},
		{ID: "y", Title: "Y", Artist: "B", Artists: []string{"B"}},
		{ID: "x", Title: "duplicate", Artist: "A2", Artists: []string{"A2"}},
	}
	got := Pick(dup, Profile{}, nil, seed, 30)
	if len(got) != 2 {
		t.Fatalf("dedup len = %d, want 2", len(got))
	}
	assertUniqueIDs(t, got)
	for _, tr := range got {
		if tr.ID == "x" && tr.Title != "first" {
			t.Fatalf("duplicate id should keep first occurrence, got title %q", tr.Title)
		}
	}

	// 全被 exclude 时仍返回 min(limit, 池大小)（补足阶段放回）。
	allExclude := []string{"id-000", "id-001", "id-002", "id-003", "id-004"}
	allExcluded := Pick(makePool(5), Profile{}, allExclude, seed, 30)
	if len(allExcluded) != 5 {
		t.Fatalf("all excluded len = %d, want 5", len(allExcluded))
	}
	assertUniqueIDs(t, allExcluded)
}

func TestPickLargePool(t *testing.T) {
	pool := make([]store.Track, 0, 1200)
	for i := 0; i < 1200; i++ {
		name := fmt.Sprintf("Artist %d", i%50)
		pool = append(pool, store.Track{
			ID:      fmt.Sprintf("big-%04d", i),
			Title:   "T",
			Artist:  name,
			Lang:    "zh",
			Artists: []string{name},
			Tags:    []string{"tag-a"},
		})
	}
	profile := Profile{
		Langs: map[string]float64{"zh": 1},
		Tags:  map[string]float64{"tag-a": 0.5},
	}
	result := Pick(pool, profile, nil, "seed-large", 30)
	if len(result) != 30 {
		t.Fatalf("profile len = %d, want 30", len(result))
	}
	assertUniqueIDs(t, result)
	for _, tr := range result {
		if !strings.HasPrefix(tr.ID, "big-") {
			t.Fatalf("unexpected id %q", tr.ID)
		}
	}

	cold := Pick(pool, Profile{}, nil, "seed-large", 30)
	if len(cold) != 30 {
		t.Fatalf("cold len = %d, want 30", len(cold))
	}
	assertUniqueIDs(t, cold)
}
