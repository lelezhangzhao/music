// Package recommend 实现每日推荐的纯逻辑：画像清洗、打分、候选挑选。
// 不访问数据库 / HTTP / 时钟 / math/rand，结果只由入参决定。
package recommend

import (
	"hash/fnv"
	"math"
	"sort"
	"strconv"
	"strings"

	"music-server/internal/store"
)

const (
	// maxArtistTracks 同一歌手在结果中的上限（多歌手曲目每个歌手各计一次）。
	maxArtistTracks = 2
	// minStyleWindow 风格窗口的最小截断长度；窗口 = max(limit*4, 120)。
	minStyleWindow = 120
)

// Profile 是与 App 请求体 profile 一一对应的 6 维风格画像；nil map 读取返回 0。
type Profile struct {
	Langs      map[string]float64 `json:"langs"`
	Categories map[string]float64 `json:"categories"`
	Genres     map[string]float64 `json:"genres"`
	Tags       map[string]float64 `json:"tags"`
	Artists    map[string]float64 `json:"artists"`
	Decades    map[string]float64 `json:"decades"`
}

// validWeight 判断权重是否为正且有限（排除 <= 0、NaN、±Inf）。
func validWeight(v float64) bool {
	return v > 0 && !math.IsNaN(v) && !math.IsInf(v, 0)
}

// Empty 在 6 个 map 中不存在「> 0 且有限」的值时返回 true；nil map 安全。
func (p Profile) Empty() bool {
	for _, m := range []map[string]float64{p.Langs, p.Categories, p.Genres, p.Tags, p.Artists, p.Decades} {
		for _, v := range m {
			if validWeight(v) {
				return false
			}
		}
	}
	return true
}

// Sanitized 返回清洗后的新 Profile：每维丢弃 TrimSpace 后为空的 key、
// 丢弃 <= 0 / NaN / ±Inf 的值，按 (值降序, key 升序) 取前 maxPerDim 项。
// maxPerDim <= 0 返回 6 个全空 map；返回的 6 个 map 均非 nil；不修改接收者。
func (p Profile) Sanitized(maxPerDim int) Profile {
	out := Profile{
		Langs:      map[string]float64{},
		Categories: map[string]float64{},
		Genres:     map[string]float64{},
		Tags:       map[string]float64{},
		Artists:    map[string]float64{},
		Decades:    map[string]float64{},
	}
	if maxPerDim <= 0 {
		return out
	}
	sanitizeDim(out.Langs, p.Langs, maxPerDim)
	sanitizeDim(out.Categories, p.Categories, maxPerDim)
	sanitizeDim(out.Genres, p.Genres, maxPerDim)
	sanitizeDim(out.Tags, p.Tags, maxPerDim)
	sanitizeDim(out.Artists, p.Artists, maxPerDim)
	sanitizeDim(out.Decades, p.Decades, maxPerDim)
	return out
}

func sanitizeDim(dst, src map[string]float64, maxPerDim int) {
	type entry struct {
		key   string
		value float64
	}
	entries := make([]entry, 0, len(src))
	for k, v := range src {
		if strings.TrimSpace(k) == "" || !validWeight(v) {
			continue
		}
		entries = append(entries, entry{key: k, value: v})
	}
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].value != entries[j].value {
			return entries[i].value > entries[j].value
		}
		return entries[i].key < entries[j].key
	})
	if len(entries) > maxPerDim {
		entries = entries[:maxPerDim]
	}
	for _, e := range entries {
		dst[e.key] = e.value
	}
}

// stableHash 为 FNV-1a 64 哈希；Pick 的所有确定性排序都基于它。
func stableHash(s string) uint64 {
	h := fnv.New64a()
	_, _ = h.Write([]byte(s))
	return h.Sum64()
}

// decadeOf 返回曲目年代键（如 2005 → "2000"）；year < 1900 视为缺失。
func decadeOf(year int) string {
	if year < 1900 {
		return ""
	}
	return strconv.Itoa(year / 10 * 10)
}

// artistKeys 返回去重后的歌手键：t.Artists 逐项 TrimSpace 去空去重（保留首次出现）；
// 为空时回退到 TrimSpace(t.Artist)；两者皆空返回 nil。
func artistKeys(t store.Track) []string {
	var out []string
	seen := make(map[string]bool, len(t.Artists))
	for _, raw := range t.Artists {
		name := strings.TrimSpace(raw)
		if name == "" || seen[name] {
			continue
		}
		seen[name] = true
		out = append(out, name)
	}
	if len(out) > 0 {
		return out
	}
	if name := strings.TrimSpace(t.Artist); name != "" {
		return []string{name}
	}
	return nil
}

// tagKeys 返回 t.Tags ∪ t.UserTags 逐项 TrimSpace 去空、按集合去重的结果（保留首次出现）。
func tagKeys(t store.Track) []string {
	var out []string
	seen := make(map[string]bool, len(t.Tags)+len(t.UserTags))
	for _, list := range [][]string{t.Tags, t.UserTags} {
		for _, raw := range list {
			tag := strings.TrimSpace(raw)
			if tag == "" || seen[tag] {
				continue
			}
			seen[tag] = true
			out = append(out, tag)
		}
	}
	return out
}

// Score 计算单曲与画像的匹配分（无负贡献，缺 key 记 0）；标量字段先 TrimSpace 再查表。
func Score(t store.Track, p Profile) float64 {
	score := p.Langs[strings.TrimSpace(t.Lang)] +
		p.Categories[strings.TrimSpace(t.Category)] +
		p.Genres[strings.TrimSpace(t.Genre)]
	for _, tag := range tagKeys(t) {
		score += p.Tags[tag]
	}
	for _, artist := range artistKeys(t) {
		score += p.Artists[artist]
	}
	if decade := decadeOf(t.Year); decade != "" {
		score += p.Decades[decade]
	}
	return score
}

type hashedTrack struct {
	track store.Track
	hash  uint64
}

type scoredTrack struct {
	track store.Track
	score float64
	base  uint64
}

// sortByHash 按 (hash 升序, id 升序) 做全序排序。
func sortByHash(list []hashedTrack) {
	sort.Slice(list, func(i, j int) bool {
		if list[i].hash != list[j].hash {
			return list[i].hash < list[j].hash
		}
		return list[i].track.ID < list[j].track.ID
	})
}

// hashTracks 为每首曲目计算 seed 域哈希：domain 为空 → base 域；否则 seed|domain|id。
func hashTracks(tracks []store.Track, seed, domain string) []hashedTrack {
	out := make([]hashedTrack, 0, len(tracks))
	for _, t := range tracks {
		key := seed + "|" + t.ID
		if domain != "" {
			key = seed + "|" + domain + "|" + t.ID
		}
		out = append(out, hashedTrack{track: t, hash: stableHash(key)})
	}
	return out
}

// Pick 从 pool 中按画像 p、排除列表 exclude、种子 seed 挑选 limit 首曲目。
// 确定性：不使用 math/rand、不读时钟、不依赖 map 遍历顺序。
// 后置：返回非 nil 切片；长度 == min(limit, pool 按 ID 去重后的曲目数)；
// id 不重复；元素均来自 pool；同入参多次调用逐项相同。
func Pick(pool []store.Track, p Profile, exclude []string, seed string, limit int) []store.Track {
	if limit <= 0 {
		return []store.Track{}
	}

	// 1) pool 按 ID 去重（保留首次出现）。
	uniq := make([]store.Track, 0, len(pool))
	byID := make(map[string]store.Track, len(pool))
	for _, t := range pool {
		if _, ok := byID[t.ID]; ok {
			continue
		}
		byID[t.ID] = t
		uniq = append(uniq, t)
	}
	if len(uniq) == 0 {
		return []store.Track{}
	}

	// 2) 规范化 exclude：TrimSpace、去空、去重（保留首次出现顺序）。
	excludeOrder := make([]string, 0, len(exclude))
	excludeSet := make(map[string]bool, len(exclude))
	for _, raw := range exclude {
		id := strings.TrimSpace(raw)
		if id == "" || excludeSet[id] {
			continue
		}
		excludeSet[id] = true
		excludeOrder = append(excludeOrder, id)
	}

	// 3) 候选 = 不在 exclude 中的曲目。
	cand := make([]store.Track, 0, len(uniq))
	for _, t := range uniq {
		if !excludeSet[t.ID] {
			cand = append(cand, t)
		}
	}

	capHint := limit
	if capHint > len(uniq) {
		capHint = len(uniq)
	}
	selected := make([]store.Track, 0, capHint)
	selectedSet := make(map[string]bool, capHint)
	artistCount := make(map[string]int)

	// add 直接加入（忽略歌手上限），但仍累计歌手计数以保持后续 take 的一致性。
	add := func(t store.Track) {
		selected = append(selected, t)
		selectedSet[t.ID] = true
		for _, a := range artistKeys(t) {
			artistCount[a]++
		}
	}
	// take 遵守歌手上限（任一歌手已满 2 首则不可取）。
	take := func(t store.Track) bool {
		keys := artistKeys(t)
		for _, a := range keys {
			if artistCount[a] >= maxArtistTracks {
				return false
			}
		}
		add(t)
		return true
	}

	if p.Empty() {
		// 4) 冷启动：cand 按 (baseHash 升序, id 升序)。
		ordered := hashTracks(cand, seed, "")
		sortByHash(ordered)
		for _, h := range ordered {
			if len(selected) >= limit {
				break
			}
			take(h.track)
		}
		// 仍不足：按 ordered 继续遍历未选中者，忽略歌手上限直接加入。
		for _, h := range ordered {
			if len(selected) >= limit {
				break
			}
			if selectedSet[h.track.ID] {
				continue
			}
			add(h.track)
		}
	} else {
		// 5) 有画像：风格池 = cand 中 Score > 0 的曲目。
		stylePool := make([]scoredTrack, 0, len(cand))
		for _, t := range cand {
			if sc := Score(t, p); sc > 0 {
				stylePool = append(stylePool, scoredTrack{
					track: t,
					score: sc,
					base:  stableHash(seed + "|" + t.ID),
				})
			}
		}
		// 按 (Score 降序, baseHash 升序, id 升序) 截断到风格窗口 max(limit*4, 120)。
		sort.Slice(stylePool, func(i, j int) bool {
			if stylePool[i].score != stylePool[j].score {
				return stylePool[i].score > stylePool[j].score
			}
			if stylePool[i].base != stylePool[j].base {
				return stylePool[i].base < stylePool[j].base
			}
			return stylePool[i].track.ID < stylePool[j].track.ID
		})
		window := limit * 4
		if window < minStyleWindow {
			window = minStyleWindow
		}
		if len(stylePool) > window {
			stylePool = stylePool[:window]
		}
		// 窗口内按 (baseHash 升序, id 升序) 重排。
		sort.Slice(stylePool, func(i, j int) bool {
			if stylePool[i].base != stylePool[j].base {
				return stylePool[i].base < stylePool[j].base
			}
			return stylePool[i].track.ID < stylePool[j].track.ID
		})
		// 风格位 = limit * 4 / 5。
		styleTarget := limit * 4 / 5
		for _, s := range stylePool {
			if len(selected) >= styleTarget {
				break
			}
			take(s.track)
		}
		// 6) 探索位：cand 中未选中曲目按 (exploreHash 升序, id 升序) 补齐。
		restCand := make([]store.Track, 0, len(cand))
		for _, t := range cand {
			if !selectedSet[t.ID] {
				restCand = append(restCand, t)
			}
		}
		rest := hashTracks(restCand, seed, "explore")
		sortByHash(rest)
		for _, h := range rest {
			if len(selected) >= limit {
				break
			}
			take(h.track)
		}
	}

	// 7) 补足①：按 excludeOrder（旧→新）顺序放回，守歌手上限。
	if len(selected) < limit {
		for _, id := range excludeOrder {
			if len(selected) >= limit {
				break
			}
			t, ok := byID[id]
			if !ok || selectedSet[id] {
				continue
			}
			take(t)
		}
	}

	// 8) 补足②：仍不足则从剩余曲目（含 exclude 中未选入者）按
	// (Score 降序, baseHash 升序, id 升序) 依次加入，忽略歌手上限。
	if len(selected) < limit {
		remaining := make([]scoredTrack, 0, len(uniq)-len(selected))
		for _, t := range uniq {
			if selectedSet[t.ID] {
				continue
			}
			remaining = append(remaining, scoredTrack{
				track: t,
				score: Score(t, p),
				base:  stableHash(seed + "|" + t.ID),
			})
		}
		sort.Slice(remaining, func(i, j int) bool {
			if remaining[i].score != remaining[j].score {
				return remaining[i].score > remaining[j].score
			}
			if remaining[i].base != remaining[j].base {
				return remaining[i].base < remaining[j].base
			}
			return remaining[i].track.ID < remaining[j].track.ID
		})
		for _, s := range remaining {
			if len(selected) >= limit {
				break
			}
			add(s.track)
		}
	}

	// 9) 输出打散：按 (orderHash 升序, id 升序) 排序后返回非 nil 切片。
	ordered := make([]hashedTrack, 0, len(selected))
	for _, t := range selected {
		ordered = append(ordered, hashedTrack{track: t, hash: stableHash(seed + "|order|" + t.ID)})
	}
	sortByHash(ordered)
	out := make([]store.Track, 0, len(ordered))
	for _, h := range ordered {
		out = append(out, h.track)
	}
	return out
}
