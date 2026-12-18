package main

import (
	"strings"
	"testing"
)

func TestRunRequiresReleaseNotes(t *testing.T) {
	err := run(
		t.TempDir(),
		"app.apk",
		"com.localmusic.music_app",
		23,
		"0.2.21",
		strings.Repeat("a", 64),
		1,
		false,
		"   ",
		3,
	)
	if err == nil {
		t.Fatal("expected error when release notes are blank")
	}
	if !strings.Contains(err.Error(), "notes") {
		t.Fatalf("expected notes error, got %v", err)
	}
}
