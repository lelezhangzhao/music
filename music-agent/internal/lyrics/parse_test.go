package lyrics

import "testing"

func TestParseSyncedMultiTagsAndSort(t *testing.T) {
	raw := "[00:12.34][00:20.50]副歌\n[00:15]主歌\n[00:00.5]开头"
	synced, lines := Parse(raw)
	if !synced {
		t.Fatalf("expected synced=true")
	}
	if len(lines) != 4 {
		t.Fatalf("expected 4 lines, got %d: %#v", len(lines), lines)
	}
	want := []Line{
		{TimeMs: 500, Text: "开头"},
		{TimeMs: 12340, Text: "副歌"},
		{TimeMs: 15000, Text: "主歌"},
		{TimeMs: 20500, Text: "副歌"},
	}
	for i := range want {
		if lines[i] != want[i] {
			t.Fatalf("line %d = %#v, want %#v", i, lines[i], want[i])
		}
	}
}

func TestParseOffsetAndEnhancedTags(t *testing.T) {
	raw := "[offset:500]\n[00:01.00]<00:01.00>你<00:01.50>好\r\n[00:02.00] 世界  "
	synced, lines := Parse(raw)
	if !synced {
		t.Fatalf("expected synced=true")
	}
	if len(lines) != 2 {
		t.Fatalf("expected 2 lines, got %#v", lines)
	}
	if lines[0].TimeMs != 500 || lines[0].Text != "你好" {
		t.Fatalf("line0 = %#v", lines[0])
	}
	if lines[1].TimeMs != 1500 || lines[1].Text != "世界" {
		t.Fatalf("line1 = %#v", lines[1])
	}
}

func TestParseOffsetClampsAtZero(t *testing.T) {
	synced, lines := Parse("[offset:5000]\n[00:01.00]A")
	if !synced || len(lines) != 1 || lines[0].TimeMs != 0 {
		t.Fatalf("unexpected parse result synced=%v lines=%#v", synced, lines)
	}
}

func TestParsePlainText(t *testing.T) {
	raw := " 第一行 \n\n 第二行\r\n第三行"
	synced, lines := Parse(raw)
	if synced {
		t.Fatalf("expected synced=false")
	}
	if len(lines) != 3 {
		t.Fatalf("expected 3 lines, got %#v", lines)
	}
	for i, l := range lines {
		if l.TimeMs != 0 || l.Text == "" {
			t.Fatalf("line %d = %#v", i, l)
		}
	}
	if lines[1].Text != "第二行" {
		t.Fatalf("line1 text = %q", lines[1].Text)
	}
}

func TestParseEmptyAndOnlyTimeTags(t *testing.T) {
	synced, lines := Parse("[00:01.00]\n[00:02.00]   ")
	if !synced {
		t.Fatalf("expected synced=true when time tags exist")
	}
	if len(lines) != 0 {
		t.Fatalf("expected no lines, got %#v", lines)
	}
}
