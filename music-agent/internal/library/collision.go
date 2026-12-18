package library

import (
	"fmt"
	"sort"
	"strings"
)

type nameItem struct {
	oldRel      string
	dir         string // "" for top-level files
	ext         string // includes leading dot, preserves case
	desiredStem string
	locked      bool
}

func splitRelDirBase(rel string) (dir, base string) {
	i := strings.LastIndex(rel, "/")
	if i < 0 {
		return "", rel
	}
	return rel[:i], rel[i+1:]
}

func relStemNoExt(base, ext string) string {
	if ext != "" && len(base) >= len(ext) && strings.EqualFold(base[len(base)-len(ext):], ext) {
		return base[:len(base)-len(ext)]
	}
	return stemOf(base)
}

func preferredSuffix(it nameItem) int {
	_, curBase := splitRelDirBase(it.oldRel)
	curStem := relStemNoExt(curBase, it.ext)
	if strings.EqualFold(curStem, it.desiredStem) {
		return 0
	}
	if len(curStem) > len(it.desiredStem) && strings.EqualFold(curStem[:len(it.desiredStem)], it.desiredStem) {
		rest := curStem[len(it.desiredStem):]
		if trailingNumSfxRe.MatchString(rest) {
			var n int
			if _, err := fmt.Sscanf(rest, " (%d)", &n); err == nil && n >= 2 {
				return n
			}
		}
	}
	return -1
}

// resolveCollisionNames assigns a unique final relative path to every item.
// Locked items keep their current names. Non-locked items receive their desired
// canonical stem, with a stable " (2)", " (3)" suffix when names collide.
func resolveCollisionNames(items []nameItem) []string {
	out := make([]string, len(items))
	taken := make(map[string]bool, len(items))
	key := func(dir, stem, ext string) string {
		return strings.ToLower(dir) + "\x00" + strings.ToLower(stem) + "\x00" + strings.ToLower(ext)
	}
	fullRel := func(it nameItem, stem string) string {
		if it.dir == "" {
			return stem + it.ext
		}
		return it.dir + "/" + stem + it.ext
	}
	type pending struct {
		idx  int
		pref int
	}
	var rest []pending
	for i, it := range items {
		if !it.locked {
			continue
		}
		k := key(it.dir, it.desiredStem, it.ext)
		if taken[k] {
			rest = append(rest, pending{idx: i, pref: 0})
			continue
		}
		taken[k] = true
		out[i] = fullRel(it, it.desiredStem)
	}
	for i, it := range items {
		if it.locked {
			continue
		}
		pref := preferredSuffix(it)
		if pref == 0 {
			k := key(it.dir, it.desiredStem, it.ext)
			if !taken[k] {
				taken[k] = true
				out[i] = fullRel(it, it.desiredStem)
				continue
			}
		}
		rest = append(rest, pending{idx: i, pref: pref})
	}
	rank := func(p int) int {
		if p > 0 {
			return p
		}
		if p == 0 {
			return 1
		}
		return 1 << 30
	}
	sort.SliceStable(rest, func(a, b int) bool {
		ra, rb := rank(rest[a].pref), rank(rest[b].pref)
		if ra != rb {
			return ra < rb
		}
		return items[rest[a].idx].oldRel < items[rest[b].idx].oldRel
	})
	for _, p := range rest {
		it := items[p.idx]
		assign := func(stem string) bool {
			k := key(it.dir, stem, it.ext)
			if taken[k] {
				return false
			}
			taken[k] = true
			out[p.idx] = fullRel(it, stem)
			return true
		}
		assigned := false
		if p.pref > 0 {
			if assign(fmt.Sprintf("%s (%d)", it.desiredStem, p.pref)) {
				assigned = true
			}
		} else if p.pref == 0 {
			if assign(it.desiredStem) {
				assigned = true
			}
		}
		if !assigned && p.pref == -1 {
			if assign(it.desiredStem) {
				assigned = true
			}
		}
		if !assigned {
			n := 2
			for !assign(fmt.Sprintf("%s (%d)", it.desiredStem, n)) {
				n++
			}
		}
	}
	return out
}
