package library

import (
	"context"
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/fsnotify/fsnotify"
)

// Watch monitors the library directory and invokes onChange (debounced) when files appear or change.
func (l *Library) Watch(ctx context.Context, onChange func()) error {
	w, err := fsnotify.NewWatcher()
	if err != nil {
		return err
	}
	addTree := func(root string) {
		_ = filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
			if err != nil || !d.IsDir() {
				return nil
			}
			if path != root && strings.HasPrefix(d.Name(), ".") {
				return filepath.SkipDir
			}
			rel, _ := filepath.Rel(l.root, path)
			if rel != "." && strings.Count(filepath.ToSlash(rel), "/") > 1 {
				return filepath.SkipDir
			}
			if err := w.Add(path); err != nil {
				log.Printf("watch: add %s: %v", path, err)
			}
			return nil
		})
	}
	addTree(l.root)

	var timer *time.Timer
	fire := func() {
		if timer != nil {
			timer.Stop()
		}
		timer = time.AfterFunc(1500*time.Millisecond, onChange)
	}

	go func() {
		defer w.Close()
		for {
			select {
			case <-ctx.Done():
				return
			case ev, ok := <-w.Events:
				if !ok {
					return
				}
				if ev.Has(fsnotify.Create) {
					if info, err := os.Stat(ev.Name); err == nil && info.IsDir() {
						if err := w.Add(ev.Name); err != nil {
							log.Printf("watch: add %s: %v", ev.Name, err)
						}
						fire()
						continue
					}
				}
				relevant := false
				ext := strings.ToLower(strings.TrimPrefix(filepath.Ext(ev.Name), "."))
				if supportedExt[ext] {
					relevant = true
				}
				// Atomic os.replace from *.part -> *.mp3 may surface as Rename/Remove/Create on the .part name.
				if ev.Op&(fsnotify.Create|fsnotify.Rename|fsnotify.Remove) != 0 {
					relevant = true
				}
				if relevant {
					fire()
				}
			case err, ok := <-w.Errors:
				if !ok {
					return
				}
				log.Printf("watch error: %v", err)
			}
		}
	}()
	return nil
}
