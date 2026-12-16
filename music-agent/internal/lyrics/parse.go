package lyrics

import (
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// Line is one parsed lyric line. For plain (unsynced) lyrics TimeMs is 0.
type Line struct {
	TimeMs int64  `json:"time_ms"`
	Text   string `json:"text"`
}

var (
	timeTagRe     = regexp.MustCompile(`\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]`)
	offsetTagRe   = regexp.MustCompile(`(?i)\[offset:\s*([+-]?\d+)\s*\]`)
	enhancedTagRe = regexp.MustCompile(`<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>`)
)

// Parse is the single LRC/plain-text parser used by the whole agent. It
// supports multiple time tags per line, [offset:±ms] (positive moves lines
// earlier), enhanced LRC <mm:ss.xx> tags and falls back to plain lyrics when no
// time tags exist.
func Parse(raw string) (synced bool, lines []Line) {
	raw = strings.ReplaceAll(raw, "\r\n", "\n")
	raw = strings.ReplaceAll(raw, "\r", "\n")
	source := strings.Split(raw, "\n")

	var offsetMs int64
	for _, line := range source {
		if m := offsetTagRe.FindStringSubmatch(line); len(m) == 2 {
			if v, err := strconv.ParseInt(strings.TrimSpace(m[1]), 10, 64); err == nil {
				offsetMs = v
			}
		}
	}

	type timedEntry struct {
		timeMs int64
		order  int
		text   string
	}
	entries := make([]timedEntry, 0, len(source))
	order := 0
	sawTimeTag := false

	for _, line := range source {
		matches := timeTagRe.FindAllStringSubmatch(line, -1)
		if len(matches) == 0 {
			continue
		}
		sawTimeTag = true
		text := timeTagRe.ReplaceAllString(line, " ")
		text = enhancedTagRe.ReplaceAllString(text, "")
		text = strings.TrimSpace(collapseSpaces(text))
		if text == "" {
			continue
		}
		for _, m := range matches {
			minutes, _ := strconv.ParseInt(m[1], 10, 64)
			seconds, _ := strconv.ParseInt(m[2], 10, 64)
			var ms int64
			if len(m) > 3 && m[3] != "" {
				frac := m[3]
				switch len(frac) {
				case 1:
					v, _ := strconv.ParseInt(frac, 10, 64)
					ms = v * 100
				case 2:
					v, _ := strconv.ParseInt(frac, 10, 64)
					ms = v * 10
				default:
					if len(frac) > 3 {
						frac = frac[:3]
					}
					ms, _ = strconv.ParseInt(frac, 10, 64)
				}
			}
			total := minutes*60000 + seconds*1000 + ms - offsetMs
			if total < 0 {
				total = 0
			}
			entries = append(entries, timedEntry{timeMs: total, order: order, text: text})
			order++
		}
	}

	if !sawTimeTag {
		out := make([]Line, 0, len(source))
		for _, line := range source {
			text := strings.TrimSpace(line)
			if text == "" {
				continue
			}
			out = append(out, Line{Text: text})
		}
		return false, out
	}

	sort.SliceStable(entries, func(i, j int) bool {
		if entries[i].timeMs != entries[j].timeMs {
			return entries[i].timeMs < entries[j].timeMs
		}
		return entries[i].order < entries[j].order
	})
	out := make([]Line, 0, len(entries))
	for _, e := range entries {
		out = append(out, Line{TimeMs: e.timeMs, Text: e.text})
	}
	return true, out
}

func collapseSpaces(s string) string {
	return strings.Join(strings.Fields(s), " ")
}
