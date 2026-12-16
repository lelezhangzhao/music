package lyrics

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"strings"
	"sync"
)

const (
	StatusOK           = "ok"
	StatusInstrumental = "instrumental"
	StatusNotFound     = "not_found"
	StatusError        = "error"
	StatusPending      = "pending"

	SourceManual   = "manual"
	SourceLRCFile  = "lrc_file"
	SourceEmbedded = "embedded"
	SourceLRCLIB   = "lrclib"
)

// Record is one row of the SQLite lyrics table plus its derived ETag.
type Record struct {
	TrackID       string `json:"track_id"`
	Status        string `json:"status"`
	Source        string `json:"source,omitempty"`
	Synced        bool   `json:"synced"`
	Lines         []Line `json:"lines,omitempty"`
	MatchedTitle  string `json:"matched_title,omitempty"`
	MatchedArtist string `json:"matched_artist,omitempty"`
	Version       int64  `json:"version"`
	UpdatedAt     int64  `json:"updated_at"`
	CheckedAt     int64  `json:"checked_at"`
	LastError     string `json:"last_error,omitempty"`
	ETag          string `json:"etag,omitempty"`
}

// ComputeETag returns the strong ETag for the record's current version.
func (r *Record) ComputeETag() string {
	if r == nil || r.TrackID == "" {
		return ""
	}
	return fmt.Sprintf(`"%s-%d"`, r.TrackID, r.Version)
}

// State is the lightweight view used by the background filler.
type State struct {
	Status    string
	Source    string
	CheckedAt int64
	Version   int64
}

// Stats summarises lyrics coverage for /lyrics/stats.
type Stats struct {
	Total        int `json:"total"`
	OK           int `json:"ok"`
	Instrumental int `json:"instrumental"`
	NotFound     int `json:"not_found"`
	Error        int `json:"error"`
	Pending      int `json:"pending"`
	Manual       int `json:"manual"`
	Done         int `json:"done"`
}

// Store persists parsed lyrics in the agent's SQLite database.
type Store struct {
	db *sql.DB
	mu sync.Mutex
}

func NewStore(db *sql.DB) *Store {
	return &Store{db: db}
}

func scanRecord(scanner interface{ Scan(dest ...any) error }) (*Record, error) {
	var rec Record
	var synced int
	var linesJSON string
	err := scanner.Scan(
		&rec.TrackID, &rec.Status, &rec.Source, &synced, &linesJSON,
		&rec.MatchedTitle, &rec.MatchedArtist, &rec.Version,
		&rec.UpdatedAt, &rec.CheckedAt, &rec.LastError,
	)
	if err != nil {
		return nil, err
	}
	rec.Synced = synced != 0
	if strings.TrimSpace(linesJSON) != "" {
		var lines []Line
		if err := json.Unmarshal([]byte(linesJSON), &lines); err == nil {
			rec.Lines = lines
		}
	}
	rec.ETag = rec.ComputeETag()
	return &rec, nil
}

// Get returns nil, nil when no row exists for trackID.
func (s *Store) Get(ctx context.Context, trackID string) (*Record, error) {
	row := s.db.QueryRowContext(ctx, `SELECT track_id, status, source, synced, lines,
		matched_title, matched_artist, version, updated_at, checked_at, last_error
		FROM lyrics WHERE track_id = ?`, trackID)
	rec, err := scanRecord(row)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return rec, nil
}

// Put inserts or updates a record, bumping version on every write.
func (s *Store) Put(ctx context.Context, rec *Record) (*Record, error) {
	if rec == nil || rec.TrackID == "" {
		return nil, fmt.Errorf("lyrics: empty track id")
	}
	synced := 0
	if rec.Synced {
		synced = 1
	}
	linesJSON := ""
	if len(rec.Lines) > 0 {
		raw, err := json.Marshal(rec.Lines)
		if err != nil {
			return nil, err
		}
		linesJSON = string(raw)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `INSERT INTO lyrics
		(track_id, status, source, synced, lines, matched_title, matched_artist,
		 version, updated_at, checked_at, last_error)
		VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?)
		ON CONFLICT(track_id) DO UPDATE SET
			status=excluded.status, source=excluded.source, synced=excluded.synced,
			lines=excluded.lines, matched_title=excluded.matched_title,
			matched_artist=excluded.matched_artist, version=lyrics.version+1,
			updated_at=excluded.updated_at, checked_at=excluded.checked_at,
			last_error=excluded.last_error`,
		rec.TrackID, rec.Status, rec.Source, synced, linesJSON,
		rec.MatchedTitle, rec.MatchedArtist, rec.UpdatedAt, rec.CheckedAt, rec.LastError)
	if err != nil {
		return nil, err
	}
	return s.Get(ctx, rec.TrackID)
}

func (s *Store) Delete(ctx context.Context, trackID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `DELETE FROM lyrics WHERE track_id = ?`, trackID)
	return err
}

// States returns status metadata for every stored row.
func (s *Store) States(ctx context.Context) (map[string]State, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT track_id, status, source, checked_at, version FROM lyrics`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[string]State)
	for rows.Next() {
		var id string
		var st State
		if err := rows.Scan(&id, &st.Status, &st.Source, &st.CheckedAt, &st.Version); err != nil {
			return nil, err
		}
		out[id] = st
	}
	return out, rows.Err()
}

// Counts aggregates status counts plus the number of manual overrides.
func (s *Store) Counts(ctx context.Context) (map[string]int, int, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT status, COUNT(*) FROM lyrics GROUP BY status`)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	counts := make(map[string]int)
	for rows.Next() {
		var status string
		var n int
		if err := rows.Scan(&status, &n); err != nil {
			return nil, 0, err
		}
		counts[status] = n
	}
	if err := rows.Err(); err != nil {
		return nil, 0, err
	}
	var manual int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM lyrics WHERE source = ?`, SourceManual).Scan(&manual); err != nil {
		return nil, 0, err
	}
	return counts, manual, nil
}
