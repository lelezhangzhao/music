package library

import (
	"sort"
	"strings"
	"unicode/utf8"
)

type folderInfo struct {
	Orient     string
	SingleSong bool
	UniformBad map[string]bool
	MetaArtist string
}

type folderTrack struct {
	base      string
	tagTitle  string
	tagArtist string
}

func computeFolderInfo(rs []folderTrack, metaArtist string) folderInfo {
	info := folderInfo{
		Orient:     "left",
		SingleSong: true,
		UniformBad: map[string]bool{},
		MetaArtist: metaArtist,
	}
	if len(rs) == 0 {
		return info
	}
	if len(rs) >= 5 {
		cnt := map[string]int{}
		emptyArt := map[string]int{}
		for _, r := range rs {
			stemRef := cleanTitle(stemOf(r.base))
			tt := cleanTagTitle(r.tagTitle, r.tagArtist, stemRef)
			if tt != "" && !isBadTitle(tt) {
				k := normCmp(tt)
				cnt[k]++
				if cleanArtist(r.tagArtist, false) == "" {
					emptyArt[k]++
				}
			}
		}
		threshold := int(float64(len(rs)) * 0.3)
		if threshold < 5 {
			threshold = 5
		}
		for k, c := range cnt {
			if k == "" {
				continue
			}
			if c >= threshold {
				info.UniformBad[k] = true
			} else if c >= 5 && emptyArt[k]*10 >= c*8 {
				info.UniformBad[k] = true
			}
		}
	}
	distinct := map[string]bool{}
	for _, r := range rs {
		st := stripMetaPrefix(cleanTitle(stemOf(r.base)))
		if k := normCmp(st); k != "" {
			distinct[k] = true
		}
	}
	info.SingleSong = len(distinct) <= 1

	leftv, rightv := 0, 0
	for _, r := range rs {
		ta := cleanArtist(r.tagArtist, false)
		stemRef := cleanTitle(stemOf(r.base))
		tt := cleanTagTitle(r.tagTitle, r.tagArtist, stemRef)
		if tt == "" || isBadTitle(tt) {
			continue
		}
		stem := stripMetaPrefix(cleanTitle(stemOf(r.base)))
		pairs := splitSeparators(stem)
		if len(pairs) == 0 {
			continue
		}
		l, rr := pairs[0][0], pairs[0][1]
		if ta != "" {
			if artistMatches(l, ta) && !artistMatches(rr, ta) {
				leftv++
			} else if artistMatches(rr, ta) && !artistMatches(l, ta) {
				rightv++
			}
		} else {
			lm := sideMatches(l, tt)
			rm := sideMatches(rr, tt)
			if lm && !rm {
				rightv++
			} else if rm && !lm {
				leftv++
			}
		}
	}
	if len(rs) == 1 {
		info.Orient = "right"
	} else if rightv >= 2 && rightv >= 2*leftv {
		info.Orient = "right"
	} else if leftv >= 2 && leftv >= 2*rightv {
		info.Orient = "left"
	} else {
		info.Orient = "left"
	}
	return info
}

type cand struct {
	title  string
	artist string
	src    string
	weight int
	dir    string
}

// resolveMeta resolves normalized (title, artist, source) for a file using its
// embedded tags, filename, Excel metadata and folder-level context.
func resolveMeta(rel, base string, tg embeddedTags, meta *ExcelMeta, fin *folderInfo, ov *overrideRow) (string, string, string) {
	nested := strings.Contains(rel, "/")
	if fin == nil {
		fin = &folderInfo{Orient: "right", SingleSong: true, UniformBad: map[string]bool{}}
	}
	dirOrient := fin.Orient
	if !nested {
		dirOrient = "right"
	} else if dirOrient == "" {
		dirOrient = "left"
	}

	rawName := base
	if !nested {
		rawName = leadingRIDRe.ReplaceAllString(base, "")
	}
	rawStemFull := cleanTitle(stemOf(rawName))

	ta := cleanArtist(tg.Artist, false)
	if hasReplacementChar(ta) {
		ta = ""
	}
	tt := cleanTagTitle(tg.Title, tg.Artist, rawStemFull)
	ttSuspect := false
	if tt != "" {
		ncTT := normCmp(tt)
		ncRaw := normCmp(rawStemFull)
		switch {
		case isBadTitle(tt):
			ttSuspect = true
		case fin.UniformBad[ncTT]:
			ttSuspect = true
		case isTracknumTitle(tt) && !strings.Contains(ncRaw, ncTT):
			ttSuspect = true
		case allDigitsRe.MatchString(tt) && !strings.Contains(ncRaw, ncTT) && nonDigitSpaceRe.MatchString(rawStemFull):
			ttSuspect = true
		case ta != "" && ncTT == normCmp(ta):
			ttSuspect = true
		}
	}
	if ttSuspect {
		tt = ""
	}
	ttValid := tt != ""
	taValid := ta != ""

	var metaPair *excelPairResult
	if meta != nil {
		metaPair = looksReliableMetaPair(meta, rawStemFull, nested, fin.SingleSong)
	}

	ctx := make([]string, 0, 4)
	if !nested && meta != nil && meta.RawArtist != "" {
		ctx = append(ctx, meta.RawArtist)
	}
	if nested && fin.MetaArtist != "" {
		if !anyArtistMatches(fin.MetaArtist, ctx) {
			ctx = append(ctx, fin.MetaArtist)
		}
	}
	if tg.AlbumArtist != "" {
		if caa := cleanArtist(tg.AlbumArtist, false); caa != "" {
			if !anyArtistMatches(caa, ctx) {
				ctx = append(ctx, caa)
			}
		}
	}
	if metaPair != nil && metaPair.Artist != "" {
		if !anyArtistMatches(metaPair.Artist, ctx) {
			ctx = append(ctx, metaPair.Artist)
		}
	}

	title, artist, src := "", "", ""
	if ttValid && taValid {
		title, artist, src = tt, ta, "tag"
	} else {
		variants := makeStemVariants(stemOf(rawName), nested)
		var cands []cand
		idx := map[[2]string]int{}
		addCand := func(t, a, s string, w int, d string) {
			t = cleanTitle(t)
			a = cleanArtist(a, false)
			if t == "" {
				return
			}
			key := [2]string{t, a}
			if i, ok := idx[key]; ok {
				cur := cands[i]
				nd := cur.dir
				if nd == "" {
					nd = d
				}
				if w > cur.weight {
					cur.src = s
					cur.weight = w
				}
				cur.dir = nd
				cands[i] = cur
				return
			}
			idx[key] = len(cands)
			cands = append(cands, cand{title: t, artist: a, src: s, weight: w, dir: d})
		}
		for _, v := range variants {
			for _, p := range splitCandidatePairs(v) {
				addCand(p.title, p.artist, "file", 0, p.dir)
			}
		}
		if ttValid || taValid {
			tTitle := ""
			if ttValid {
				tTitle = tt
			}
			tArtist := ""
			if taValid {
				tArtist = ta
			}
			addCand(tTitle, tArtist, "tag", 2, "")
			if ttValid && !taValid && len(splitSeparators(stripMetaPrefix(tt))) > 0 {
				for _, p := range splitCandidatePairs(tt) {
					if p.artist != "" {
						addCand(p.title, p.artist, "tag", 2, p.dir)
					}
				}
			}
			if ttValid && !taValid {
				snapshot := append([]cand(nil), cands...)
				for _, c := range snapshot {
					if c.src == "file" && c.artist != "" && (c.dir == "" || c.dir == dirOrient) &&
						sideMatches(c.title, tt) && utf8.RuneCountInString(normCmp(c.title)) >= 2 {
						addCand(tt, c.artist, "tag", 4, c.dir)
					}
				}
				if m := bookTitleRe.FindStringSubmatch(tt); m != nil {
					addCand(strings.TrimSpace(m[2]+m[3]), m[1], "tag", 8, "")
				}
			}
		}
		if metaPair != nil {
			addCand(metaPair.Title, metaPair.Artist, "excel", 2, "")
		}
		if len(ctx) > 0 {
			snapshot := append([]cand(nil), cands...)
			for _, c := range snapshot {
				if c.title != "" && c.artist == "" && c.dir == "" && len(splitSeparators(c.title)) == 0 {
					addCand(c.title, ctx[0], "ctx", 1, c.dir)
				}
			}
		}

		type scoredCand struct {
			score  int
			title  string
			artist string
			src    string
		}
		scored := make([]scoredCand, 0, len(cands))
		for _, c := range cands {
			t, a := c.title, c.artist
			score := c.weight
			if isBadTitle(t) {
				score -= 12
			}
			if hasReplacementChar(a) {
				score -= 12
			}
			if a == "" {
				score -= 5
			} else {
				score += 1
			}
			if a != "" && junkExact[strings.ToLower(a)] {
				score -= 10
			}
			if ttValid && sideMatches(t, tt) {
				if normCmp(t) == normCmp(tt) {
					score += 10
				} else {
					score += 5
				}
			}
			if taValid && artistMatches(a, ta) {
				if normCmp(a) == normCmp(ta) {
					score += 10
				} else {
					score += 5
				}
			}
			if a != "" && len(ctx) > 0 {
				for _, cx := range ctx {
					if artistMatches(a, cx) {
						if normCmp(a) == normCmp(cx) {
							score += 9
						} else {
							score += 5
						}
						break
					}
				}
			}
			if metaPair != nil {
				if sideMatches(t, metaPair.Title) {
					if normCmp(t) == normCmp(metaPair.Title) {
						score += 6
					} else {
						score += 3
					}
				}
				if metaPair.Artist != "" && artistMatches(a, metaPair.Artist) {
					if normCmp(a) == normCmp(metaPair.Artist) {
						score += 6
					} else {
						score += 3
					}
				}
			}
			if c.dir != "" && c.dir == dirOrient {
				score += 3
			}
			if a != "" && isTracknumTitle(a) {
				score -= 8
			}
			if isTracknumTitle(t) && !(ttValid && sideMatches(t, tt)) {
				score -= 8
			}
			if a != "" && normCmp(t) == normCmp(a) {
				score -= 8
			}
			if utf8.RuneCountInString(a) > 70 {
				score -= 3
			}
			if utf8.RuneCountInString(t) > 100 {
				score -= 3
			}
			if strings.Contains(t, "_") || strings.Contains(a, "_") {
				score -= 2
			}
			lowT := strings.ToLower(t)
			if utf8.RuneCountInString(t) > 25 {
				for _, kw := range []string{"合集", "无损", "歌单", "车载", "打包", "u盘", "专辑"} {
					if strings.Contains(lowT, kw) {
						score -= 4
						break
					}
				}
			}
			scored = append(scored, scoredCand{score: score, title: t, artist: a, src: c.src})
		}
		sort.SliceStable(scored, func(i, j int) bool { return scored[i].score > scored[j].score })
		if len(scored) > 0 {
			title, artist, src = scored[0].title, scored[0].artist, scored[0].src
		}
	}

	if title == "" {
		title = cleanTitle(stemOf(rawName))
	}
	if title == "" {
		title = cleanTitle(stemOf(base))
	}
	if title == "" {
		title = "未知歌曲"
	}
	title = cleanTitle(title)
	if isBadTitle(title) {
		if alt := cleanTitle(stemOf(rawName)); alt != "" && !isBadTitle(alt) {
			title = alt
		}
	}
	artist = cleanArtist(artist, false)
	title = trimTitleArtistSuffix(title, artist)

	if ov != nil {
		if ov.Title != "" {
			title = cleanTitle(ov.Title)
		}
		if ov.Artist != "" {
			artist = cleanArtist(ov.Artist, false)
		}
		if ov.Source != "" {
			src = ov.Source
		} else {
			src = "override"
		}
	}
	return title, artist, src
}

func anyArtistMatches(a string, ctx []string) bool {
	for _, c := range ctx {
		if artistMatches(a, c) {
			return true
		}
	}
	return false
}
