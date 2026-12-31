package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

// DevMessage 是一条天工坊对话消息。
type DevMessage struct {
	Role string `json:"role"`
	Text string `json:"text"`
}

// DevQuestion 是 worker 向用户提出的确认问题。
type DevQuestion struct {
	ID      string   `json:"id"`
	Kind    string   `json:"kind"`
	Text    string   `json:"text"`
	Options []string `json:"options"`
}

// DevAnswer 是用户对问题的答复。
type DevAnswer struct {
	QuestionID string `json:"question_id"`
	Text       string `json:"text"`
	Allow      *bool  `json:"allow"`
}

// DevTask 是一次天工坊开发任务。
type DevTask struct {
	ID          string
	User        string
	Status      string
	Messages    []DevMessage
	Image       *string
	Question    *DevQuestion
	Answer      *DevAnswer
	QuestionIDs []string
	LeaseHash   string
	Expires     int64
	QueuedAt    int64
}

// DevBuild 是 worker 上传的一次试包构建记录。
type DevBuild struct {
	ID        string
	TaskID    string
	Sha256    string
	Size      int64
	CreatedAt int64
}

func encodeDevJSON(v any) (string, error) {
	raw, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	return string(raw), nil
}

func decodeDevMessages(raw string) ([]DevMessage, error) {
	if strings.TrimSpace(raw) == "" {
		return []DevMessage{}, nil
	}
	var out []DevMessage
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		return nil, err
	}
	if out == nil {
		out = []DevMessage{}
	}
	return out, nil
}

func (s *Store) scanDevTask(row interface{ Scan(...any) error }) (*DevTask, error) {
	var t DevTask
	var messages, question, answer, questionIDs sql.NullString
	var image sql.NullString
	if err := row.Scan(&t.ID, &t.User, &t.Status, &messages, &image, &question, &answer,
		&questionIDs, &t.LeaseHash, &t.Expires, &t.QueuedAt); err != nil {
		return nil, err
	}
	var err error
	if t.Messages, err = decodeDevMessages(messages.String); err != nil {
		return nil, fmt.Errorf("decode dev messages: %w", err)
	}
	if image.Valid {
		v := image.String
		t.Image = &v
	}
	if question.Valid && strings.TrimSpace(question.String) != "" && question.String != "null" {
		var q DevQuestion
		if err := json.Unmarshal([]byte(question.String), &q); err != nil {
			return nil, fmt.Errorf("decode dev question: %w", err)
		}
		if q.Options == nil {
			q.Options = []string{}
		}
		t.Question = &q
	}
	if answer.Valid && strings.TrimSpace(answer.String) != "" && answer.String != "null" {
		var a DevAnswer
		if err := json.Unmarshal([]byte(answer.String), &a); err != nil {
			return nil, fmt.Errorf("decode dev answer: %w", err)
		}
		t.Answer = &a
	}
	if questionIDs.Valid && strings.TrimSpace(questionIDs.String) != "" {
		if err := json.Unmarshal([]byte(questionIDs.String), &t.QuestionIDs); err != nil {
			return nil, fmt.Errorf("decode dev question ids: %w", err)
		}
	}
	if t.QuestionIDs == nil {
		t.QuestionIDs = []string{}
	}
	return &t, nil
}

const devTaskColumns = `id, user, status, messages, image, question, answer, question_ids, lease_hash, expires, queued_at`

func devTaskArgs(t *DevTask) ([]any, error) {
	messages, err := encodeDevJSON(t.Messages)
	if err != nil {
		return nil, err
	}
	questionIDs, err := encodeDevJSON(t.QuestionIDs)
	if err != nil {
		return nil, err
	}
	var image any
	if t.Image != nil {
		image = *t.Image
	}
	var question any
	if t.Question != nil {
		raw, err := encodeDevJSON(t.Question)
		if err != nil {
			return nil, err
		}
		question = raw
	}
	var answer any
	if t.Answer != nil {
		raw, err := encodeDevJSON(t.Answer)
		if err != nil {
			return nil, err
		}
		answer = raw
	}
	return []any{t.ID, t.User, t.Status, messages, image, question, answer, questionIDs, t.LeaseHash, t.Expires, t.QueuedAt}, nil
}

func insertDevTask(exec interface {
	Exec(string, ...any) (sql.Result, error)
}, t *DevTask) error {
	args, err := devTaskArgs(t)
	if err != nil {
		return err
	}
	_, err = exec.Exec(`INSERT INTO dev_tasks(`+devTaskColumns+`) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, args...)
	return err
}

func updateDevTask(exec interface {
	Exec(string, ...any) (sql.Result, error)
}, t *DevTask) error {
	args, err := devTaskArgs(t)
	if err != nil {
		return err
	}
	_, err = exec.Exec(`UPDATE dev_tasks SET status=?, messages=?, image=?, question=?, answer=?, question_ids=?, lease_hash=?, expires=?, queued_at=? WHERE id=? AND user=?`,
		t.Status, args[3], args[4], args[5], args[6], args[7], t.LeaseHash, t.Expires, t.QueuedAt, t.ID, t.User)
	return err
}

// CreateDevTask 新建任务。
func (s *Store) CreateDevTask(t *DevTask) error {
	return insertDevTask(s.db, t)
}

// SaveDevTask 更新任务的可变字段。
func (s *Store) SaveDevTask(t *DevTask) error {
	return updateDevTask(s.db, t)
}

// ListDevTasks 按创建时间倒序返回用户的全部任务。
func (s *Store) ListDevTasks(user string) ([]DevTask, error) {
	rows, err := s.db.Query(`SELECT `+devTaskColumns+` FROM dev_tasks WHERE user=? ORDER BY queued_at DESC, rowid DESC`, user)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []DevTask{}
	for rows.Next() {
		t, err := s.scanDevTask(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *t)
	}
	return out, rows.Err()
}

// GetDevTask 读取单个任务；不存在时返回 sql.ErrNoRows。
func (s *Store) GetDevTask(id string) (*DevTask, error) {
	row := s.db.QueryRow(`SELECT `+devTaskColumns+` FROM dev_tasks WHERE id=?`, id)
	return s.scanDevTask(row)
}

// DevBuildsByTask 返回多个任务的构建列表（按任务分组、创建时间升序）。
func (s *Store) DevBuildsByTask(taskIDs []string) (map[string][]DevBuild, error) {
	out := make(map[string][]DevBuild, len(taskIDs))
	if len(taskIDs) == 0 {
		return out, nil
	}
	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(taskIDs)), ",")
	args := make([]any, len(taskIDs))
	for i, id := range taskIDs {
		args[i] = id
		out[id] = []DevBuild{}
	}
	rows, err := s.db.Query(`SELECT id, task_id, sha256, size, created_at FROM dev_builds WHERE task_id IN (`+placeholders+`) ORDER BY created_at, rowid`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var b DevBuild
		if err := rows.Scan(&b.ID, &b.TaskID, &b.Sha256, &b.Size, &b.CreatedAt); err != nil {
			return nil, err
		}
		out[b.TaskID] = append(out[b.TaskID], b)
	}
	return out, rows.Err()
}

// ListDevBuilds 返回单个任务的构建列表。
func (s *Store) ListDevBuilds(taskID string) ([]DevBuild, error) {
	rows, err := s.db.Query(`SELECT id, task_id, sha256, size, created_at FROM dev_builds WHERE task_id=? ORDER BY created_at, rowid`, taskID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []DevBuild{}
	for rows.Next() {
		var b DevBuild
		if err := rows.Scan(&b.ID, &b.TaskID, &b.Sha256, &b.Size, &b.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	return out, rows.Err()
}

// GetDevBuild 读取单个构建。
func (s *Store) GetDevBuild(id string) (*DevBuild, error) {
	var b DevBuild
	err := s.db.QueryRow(`SELECT id, task_id, sha256, size, created_at FROM dev_builds WHERE id=?`, id).
		Scan(&b.ID, &b.TaskID, &b.Sha256, &b.Size, &b.CreatedAt)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, sql.ErrNoRows
		}
		return nil, err
	}
	return &b, nil
}

// ClaimDevTask 原子领取最早的排队任务或租约过期的活动任务。
// 没有可领取任务时返回 (nil, nil)。
func (s *Store) ClaimDevTask(user string, now int64, leaseHash string, leaseMs int64) (*DevTask, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.Rollback() }()

	row := tx.QueryRow(`SELECT `+devTaskColumns+` FROM dev_tasks WHERE user=? AND (status='queued' OR (status IN ('running','waiting','testing','building') AND expires<=?)) ORDER BY queued_at ASC, rowid ASC LIMIT 1`, user, now)
	task, err := s.scanDevTask(row)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	task.Status = "running"
	task.LeaseHash = leaseHash
	task.Expires = now + leaseMs
	task.Question = nil
	task.Answer = nil
	if err := updateDevTask(tx, task); err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return task, nil
}

// PublishDevBuild 在同一事务里把任务置为 ready 并写入构建记录。
func (s *Store) PublishDevBuild(task *DevTask, build *DevBuild) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	if err := updateDevTask(tx, task); err != nil {
		return err
	}
	if _, err := tx.Exec(`INSERT INTO dev_builds(id, task_id, sha256, size, created_at) VALUES (?, ?, ?, ?, ?)`,
		build.ID, build.TaskID, build.Sha256, build.Size, build.CreatedAt); err != nil {
		return err
	}
	return tx.Commit()
}
