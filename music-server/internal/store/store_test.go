package store

import (
	"path/filepath"
	"testing"
)

func newTestStore(t *testing.T) *Store {
	t.Helper()
	s, err := Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

func mustSync(t *testing.T, s *Store, agentID string, reset bool, tracks []Track, removed []string) {
	t.Helper()
	if err := s.Sync(agentID, 0, reset, tracks, removed); err != nil {
		t.Fatalf("sync: %v", err)
	}
}

func facetCount(items []FacetItem, value string) (int, bool) {
	for _, item := range items {
		if item.Value == value {
			return item.Count, true
		}
	}
	return 0, false
}

func TestFacetsCacheHitAndInvalidation(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "a", Title: "A", Artist: "歌手", Ext: "flac", Category: "华语", Lang: "zh"},
		{ID: "b", Title: "B", Artist: "歌手", Ext: "mp3", Category: "欧美", Lang: "en"},
	}, nil)

	filter := Filter{UserID: "u1", Categories: []string{"华语"}}
	first, err := s.Facets("agent-1", filter)
	if err != nil {
		t.Fatalf("facets: %v", err)
	}
	if first.Total != 1 {
		t.Fatalf("total = %d, want 1", first.Total)
	}
	if c, ok := facetCount(first.Categories, "华语"); !ok || c != 1 {
		t.Fatalf("categories = %+v, want 华语=1", first.Categories)
	}

	// 绕过缓存直接改库，TTL 内应仍命中旧缓存。
	if _, err := s.db.Exec(`UPDATE tracks SET category = '欧美' WHERE agent_id = ? AND id = ?`, "agent-1", "a"); err != nil {
		t.Fatalf("update track: %v", err)
	}
	cached, err := s.Facets("agent-1", filter)
	if err != nil {
		t.Fatalf("facets cached: %v", err)
	}
	if cached.Total != 1 {
		t.Fatalf("cached total = %d, want 1 (cache hit)", cached.Total)
	}

	// 修改返回值不应污染缓存。
	cached.Categories[0].Count = 999
	again, err := s.Facets("agent-1", filter)
	if err != nil {
		t.Fatalf("facets clone: %v", err)
	}
	if c, _ := facetCount(again.Categories, "华语"); c != 1 {
		t.Fatalf("cache polluted by caller mutation: %+v", again.Categories)
	}

	// 同步数据后缓存失效，反映最新结果。
	mustSync(t, s, "agent-1", false, nil, nil)
	afterSync, err := s.Facets("agent-1", filter)
	if err != nil {
		t.Fatalf("facets after sync: %v", err)
	}
	if afterSync.Total != 0 {
		t.Fatalf("total after sync = %d, want 0", afterSync.Total)
	}

	// 用户标签写操作同样使缓存失效。
	mustSync(t, s, "agent-1", false, []Track{
		{ID: "a", Title: "A", Artist: "歌手", Ext: "flac", Category: "华语", Lang: "zh"},
	}, nil)
	beforeTag, err := s.Facets("agent-1", filter)
	if err != nil {
		t.Fatalf("facets before tag: %v", err)
	}
	if len(beforeTag.UserTags) != 0 {
		t.Fatalf("user_tags = %+v, want empty", beforeTag.UserTags)
	}
	if err := s.UpdateUserTags("u1", "agent-1", []string{"a"}, []string{"红心"}, nil); err != nil {
		t.Fatalf("update user tags: %v", err)
	}
	afterTag, err := s.Facets("agent-1", filter)
	if err != nil {
		t.Fatalf("facets after tag: %v", err)
	}
	if c, ok := facetCount(afterTag.UserTags, "红心"); !ok || c != 1 {
		t.Fatalf("user_tags = %+v, want 红心=1", afterTag.UserTags)
	}
	if err := s.DeleteUserTag("u1", "agent-1", "红心"); err != nil {
		t.Fatalf("delete user tag: %v", err)
	}
	afterDelete, err := s.Facets("agent-1", filter)
	if err != nil {
		t.Fatalf("facets after delete tag: %v", err)
	}
	if len(afterDelete.UserTags) != 0 {
		t.Fatalf("user_tags after delete = %+v, want empty", afterDelete.UserTags)
	}
}

func TestApplySyncCleansOrphanUserTags(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "a", Title: "A", Artist: "歌手", Ext: "mp3"},
		{ID: "b", Title: "B", Artist: "歌手", Ext: "mp3"},
	}, nil)
	mustSync(t, s, "agent-2", true, []Track{
		{ID: "x", Title: "X", Artist: "歌手", Ext: "mp3"},
	}, nil)
	if err := s.UpdateUserTags("u1", "agent-1", []string{"a", "b"}, []string{"红心"}, nil); err != nil {
		t.Fatalf("update agent-1 tags: %v", err)
	}
	if err := s.UpdateUserTags("u1", "agent-2", []string{"x"}, []string{"红心"}, nil); err != nil {
		t.Fatalf("update agent-2 tags: %v", err)
	}

	// removed 分支清理被删曲目的用户标签。
	mustSync(t, s, "agent-1", false, nil, []string{"a"})
	rows, err := s.db.Query(`SELECT track_id FROM user_tags WHERE agent_id = ? ORDER BY track_id`, "agent-1")
	if err != nil {
		t.Fatalf("query user_tags: %v", err)
	}
	var remaining []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			t.Fatalf("scan: %v", err)
		}
		remaining = append(remaining, id)
	}
	if err := rows.Close(); err != nil {
		t.Fatalf("close rows: %v", err)
	}
	if len(remaining) != 1 || remaining[0] != "b" {
		t.Fatalf("remaining user_tags = %v, want [b]", remaining)
	}

	// reset 分支清理该 agent 的全部用户标签，且不影响其它 agent。
	if err := s.UpdateUserTags("u1", "agent-1", []string{"b"}, []string{"收藏"}, nil); err != nil {
		t.Fatalf("update more tags: %v", err)
	}
	mustSync(t, s, "agent-1", true, nil, nil)
	var count int
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM user_tags WHERE agent_id = ?`, "agent-1").Scan(&count); err != nil {
		t.Fatalf("count agent-1 tags: %v", err)
	}
	if count != 0 {
		t.Fatalf("agent-1 user_tags count = %d, want 0 after reset", count)
	}
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM user_tags WHERE agent_id = ?`, "agent-2").Scan(&count); err != nil {
		t.Fatalf("count agent-2 tags: %v", err)
	}
	if count != 1 {
		t.Fatalf("agent-2 user_tags count = %d, want 1 (untouched)", count)
	}
}
