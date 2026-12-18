package store

import (
	"path/filepath"
	"reflect"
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

func trackByID(t *testing.T, tracks []Track, id string) Track {
	t.Helper()
	for _, tr := range tracks {
		if tr.ID == id {
			return tr
		}
	}
	t.Fatalf("track %s not found in pool", id)
	return Track{}
}

func TestRecommendPool(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{
			ID: "t2", RID: "r2", Title: "B", Artist: "歌手乙", Album: "专辑B", Ext: "mp3",
			Size: 1024, Mtime: 1700000002, Duration: 210.5, Lang: "zh", Category: "华语",
			Composer: "作曲乙", Genre: "Pop", Year: 2002,
			Artists: []string{"Bob", "Alice"}, Tags: []string{"zeta", "alpha"},
		},
		{
			ID: "t1", RID: "r1", Title: "A", Artist: "歌手甲", Album: "专辑A", Ext: "flac",
			Size: 2048, Mtime: 1700000001, Duration: 190, Lang: "zh", Category: "华语",
			Composer: "作曲甲", Genre: "Rock", Year: 2001,
			Artists: []string{"Alice"}, Tags: []string{"beta", "alpha"},
		},
		{ID: "t3", Title: "C", Artist: "歌手丙", Ext: "mp3"},
	}, nil)
	mustSync(t, s, "agent-2", true, []Track{
		{ID: "t1", Title: "X", Artist: "别的", Artists: []string{"别的"}, Ext: "mp3", Tags: []string{"alpha"}},
		{ID: "x9", Title: "Y", Artist: "别的2", Ext: "mp3"},
	}, nil)

	if err := s.UpdateUserTags("u1", "agent-1", []string{"t1"}, []string{"红心", "治愈"}, nil); err != nil {
		t.Fatalf("update u1 tags t1: %v", err)
	}
	if err := s.UpdateUserTags("u1", "agent-1", []string{"t2"}, []string{"红心"}, nil); err != nil {
		t.Fatalf("update u1 tags t2: %v", err)
	}
	if err := s.UpdateUserTags("u2", "agent-1", []string{"t1"}, []string{"u2独有"}, nil); err != nil {
		t.Fatalf("update u2 tags t1: %v", err)
	}
	if err := s.UpdateUserTags("u1", "agent-2", []string{"x9"}, []string{"跨agent"}, nil); err != nil {
		t.Fatalf("update u1 tags x9: %v", err)
	}

	pool, err := s.RecommendPool("agent-1", "u1")
	if err != nil {
		t.Fatalf("recommend pool: %v", err)
	}
	if pool == nil {
		t.Fatal("pool is nil, want non-nil slice")
	}
	if len(pool) != 3 {
		t.Fatalf("len(pool) = %d, want 3 (only agent-1 tracks)", len(pool))
	}
	gotOrder := make([]string, len(pool))
	for i, tr := range pool {
		gotOrder[i] = tr.ID
	}
	if !reflect.DeepEqual(gotOrder, []string{"t1", "t2", "t3"}) {
		t.Fatalf("pool order = %v, want [t1 t2 t3]", gotOrder)
	}

	t1 := trackByID(t, pool, "t1")
	if t1.Title != "A" || t1.RID != "r1" || t1.Album != "专辑A" || t1.Ext != "flac" ||
		t1.Size != 2048 || t1.Mtime != 1700000001 || t1.Duration != 190 ||
		t1.Lang != "zh" || t1.Category != "华语" || t1.Composer != "作曲甲" || t1.Genre != "Rock" || t1.Year != 2001 {
		t.Fatalf("t1 fields not loaded correctly: %+v", t1)
	}
	if !reflect.DeepEqual(t1.Artists, []string{"Alice"}) {
		t.Fatalf("t1.Artists = %v, want [Alice]", t1.Artists)
	}
	if !reflect.DeepEqual(t1.Tags, []string{"alpha", "beta"}) {
		t.Fatalf("t1.Tags = %v, want [alpha beta] (ascending)", t1.Tags)
	}
	if !reflect.DeepEqual(t1.UserTags, []string{"治愈", "红心"}) {
		t.Fatalf("t1.UserTags = %v, want [治愈 红心] (ascending)", t1.UserTags)
	}

	t2 := trackByID(t, pool, "t2")
	if !reflect.DeepEqual(t2.Artists, []string{"Alice", "Bob"}) {
		t.Fatalf("t2.Artists = %v, want [Alice Bob] (ascending)", t2.Artists)
	}
	if !reflect.DeepEqual(t2.Tags, []string{"alpha", "zeta"}) {
		t.Fatalf("t2.Tags = %v, want [alpha zeta] (ascending)", t2.Tags)
	}
	if !reflect.DeepEqual(t2.UserTags, []string{"红心"}) {
		t.Fatalf("t2.UserTags = %v, want [红心]", t2.UserTags)
	}

	t3 := trackByID(t, pool, "t3")
	if len(t3.Artists) != 0 || len(t3.Tags) != 0 || len(t3.UserTags) != 0 {
		t.Fatalf("t3 children = artists:%v tags:%v user_tags:%v, want empty", t3.Artists, t3.Tags, t3.UserTags)
	}

	for _, tr := range pool {
		if tr.Title == "X" {
			t.Fatalf("agent-2 track leaked into agent-1 pool: %+v", tr)
		}
		for _, tag := range tr.UserTags {
			if tag == "u2独有" || tag == "跨agent" {
				t.Fatalf("unrelated user tag %q leaked into track %s", tag, tr.ID)
			}
		}
	}

	// userID 为空（或空白）时跳过 user_tags，UserTags 保持为空。
	for _, userID := range []string{"", "   "} {
		noUser, err := s.RecommendPool("agent-1", userID)
		if err != nil {
			t.Fatalf("recommend pool userID=%q: %v", userID, err)
		}
		if len(noUser) != 3 {
			t.Fatalf("userID=%q: len(pool) = %d, want 3", userID, len(noUser))
		}
		for _, tr := range noUser {
			if len(tr.UserTags) != 0 {
				t.Fatalf("userID=%q: track %s UserTags = %v, want empty", userID, tr.ID, tr.UserTags)
			}
		}
		if got := trackByID(t, noUser, "t2"); !reflect.DeepEqual(got.Tags, []string{"alpha", "zeta"}) {
			t.Fatalf("userID=%q: t2.Tags = %v, want [alpha zeta]", userID, got.Tags)
		}
	}

	// 空 agent 返回非 nil 空切片。
	empty, err := s.RecommendPool("empty-agent", "u1")
	if err != nil {
		t.Fatalf("recommend pool empty agent: %v", err)
	}
	if empty == nil || len(empty) != 0 {
		t.Fatalf("empty agent pool = %#v, want non-nil empty slice", empty)
	}
}

func TestFavoritesCRUDAndOrdering(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "a", Title: "A", Artist: "歌手", Ext: "flac", Artists: []string{"甲"}, Tags: []string{"流行"}},
		{ID: "b", Title: "B", Artist: "歌手", Ext: "mp3"},
	}, nil)
	mustSync(t, s, "agent-2", true, []Track{
		{ID: "x", Title: "X", Artist: "歌手", Ext: "mp3"},
	}, nil)

	snapshotA := `{"id":"a","title":"A快照","artist":"快照歌手","ext":"flac","size":123,"mtime":456,"artists":["甲"]}`
	if err := s.AddFavorite("u1", "agent-1", "a", snapshotA); err != nil {
		t.Fatalf("add a: %v", err)
	}
	if err := s.AddFavorite("u1", "agent-1", "b", ""); err != nil {
		t.Fatalf("add b: %v", err)
	}
	// 重复收藏幂等，顺序不变；空快照不覆盖已保存的快照。
	if err := s.AddFavorite("u1", "agent-1", "a", ""); err != nil {
		t.Fatalf("add a again: %v", err)
	}
	if err := s.UpdateUserTags("u1", "agent-1", []string{"a"}, []string{"红心"}, nil); err != nil {
		t.Fatalf("update user tags: %v", err)
	}

	list, err := s.ListFavorites("u1", "agent-1")
	if err != nil {
		t.Fatalf("list favorites: %v", err)
	}
	if len(list) != 2 || list[0].ID != "a" || list[1].ID != "b" {
		t.Fatalf("favorites = %+v, want [a b]", list)
	}
	// 曲目仍在曲库时以曲库数据为准，并装配子信息。
	if list[0].Title != "A" || !reflect.DeepEqual(list[0].Artists, []string{"甲"}) ||
		!reflect.DeepEqual(list[0].Tags, []string{"流行"}) || !reflect.DeepEqual(list[0].UserTags, []string{"红心"}) {
		t.Fatalf("track a children not assembled: %+v", list[0])
	}

	// 损坏的快照回退为仅含 ID 的最小曲目。
	if err := s.AddFavorite("u3", "agent-1", "ghost", "not-json"); err != nil {
		t.Fatalf("add ghost: %v", err)
	}
	ghost, err := s.ListFavorites("u3", "agent-1")
	if err != nil || len(ghost) != 1 || ghost[0].ID != "ghost" || ghost[0].Title != "" || ghost[0].Ext != "" {
		t.Fatalf("ghost favorite = %+v, err=%v, want minimal ghost track", ghost, err)
	}

	// 用户与 agent 隔离。
	empty, err := s.ListFavorites("u2", "agent-1")
	if err != nil || empty == nil || len(empty) != 0 {
		t.Fatalf("u2 favorites = %#v, err=%v, want empty non-nil", empty, err)
	}
	if err := s.AddFavorite("u1", "agent-2", "x", ""); err != nil {
		t.Fatalf("add x agent-2: %v", err)
	}
	other, err := s.ListFavorites("u1", "agent-2")
	if err != nil || len(other) != 1 || other[0].ID != "x" {
		t.Fatalf("agent-2 favorites = %+v, err=%v, want [x]", other, err)
	}

	// 曲库 reset 不会清空收藏；暂时缺失的曲目回退到快照，顺序保持不变。
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "b", Title: "B", Artist: "歌手", Ext: "mp3"},
	}, nil)
	missing, err := s.ListFavorites("u1", "agent-1")
	if err != nil || len(missing) != 2 || missing[0].ID != "a" || missing[1].ID != "b" {
		t.Fatalf("favorites with missing track = %+v, err=%v, want [a b]", missing, err)
	}
	if missing[0].Title != "A快照" || missing[0].Artist != "快照歌手" || missing[0].Ext != "flac" ||
		missing[0].Size != 123 || missing[0].Mtime != 456 || !reflect.DeepEqual(missing[0].Artists, []string{"甲"}) {
		t.Fatalf("missing track snapshot fallback = %+v", missing[0])
	}
	// 曲目恢复到曲库后重新以曲库数据与子信息为准。
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "b", Title: "B", Artist: "歌手", Ext: "mp3"},
		{ID: "a", Title: "A", Artist: "歌手", Ext: "flac", Artists: []string{"甲"}, Tags: []string{"流行"}},
	}, nil)
	if err := s.UpdateUserTags("u1", "agent-1", []string{"a"}, []string{"红心"}, nil); err != nil {
		t.Fatalf("update user tags again: %v", err)
	}
	restored, err := s.ListFavorites("u1", "agent-1")
	if err != nil || len(restored) != 2 || restored[0].ID != "a" || restored[1].ID != "b" {
		t.Fatalf("favorites after restore = %+v, err=%v, want [a b]", restored, err)
	}
	if restored[0].Title != "A" || !reflect.DeepEqual(restored[0].Artists, []string{"甲"}) ||
		!reflect.DeepEqual(restored[0].Tags, []string{"流行"}) || !reflect.DeepEqual(restored[0].UserTags, []string{"红心"}) {
		t.Fatalf("restored track a not refreshed from catalog: %+v", restored[0])
	}

	// 非空快照可更新；收藏顺序仍保持首次收藏时间。
	if err := s.AddFavorite("u1", "agent-1", "a", `{"id":"a","title":"A新快照","ext":"flac","size":789,"mtime":1011}`); err != nil {
		t.Fatalf("update snapshot: %v", err)
	}
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "b", Title: "B", Artist: "歌手", Ext: "mp3"},
	}, nil)
	updated, err := s.ListFavorites("u1", "agent-1")
	if err != nil || len(updated) != 2 || updated[0].ID != "a" || updated[1].ID != "b" {
		t.Fatalf("favorites after snapshot update = %+v, err=%v, want [a b]", updated, err)
	}
	if updated[0].Title != "A新快照" || updated[0].Size != 789 || updated[0].Mtime != 1011 {
		t.Fatalf("updated snapshot = %+v", updated[0])
	}

	if err := s.RemoveFavorite("u1", "agent-1", "a"); err != nil {
		t.Fatalf("remove a: %v", err)
	}
	remaining, err := s.ListFavorites("u1", "agent-1")
	if err != nil || len(remaining) != 1 || remaining[0].ID != "b" {
		t.Fatalf("favorites after remove = %+v, err=%v, want [b]", remaining, err)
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

func TestListDefaultSortPutsEmptyArtistLast(t *testing.T) {
	s := newTestStore(t)
	mustSync(t, s, "agent-1", true, []Track{
		{ID: "empty1", Title: "01电音夜店嗨曲", Artist: "", Ext: "mp3"},
		{ID: "empty2", Title: "02电音夜店嗨曲", Artist: "   ", Ext: "mp3"},
		{ID: "b", Title: "B", Artist: "b歌手", Ext: "mp3"},
		{ID: "a", Title: "A", Artist: "A歌手", Ext: "mp3"},
	}, nil)

	for _, sortKey := range []string{"", "default", "artist"} {
		tracks, total, err := s.List("agent-1", Filter{UserID: "u1", Sort: sortKey, Limit: 10})
		if err != nil {
			t.Fatalf("list sort=%q: %v", sortKey, err)
		}
		if total != 4 {
			t.Fatalf("sort=%q total = %d, want 4", sortKey, total)
		}
		got := []string{tracks[0].ID, tracks[1].ID, tracks[2].ID, tracks[3].ID}
		want := []string{"a", "b", "empty1", "empty2"}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("sort=%q order = %v, want %v", sortKey, got, want)
		}
	}
}
