package server

import (
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"

	"music-server/internal/auth"
	"music-server/internal/store"
)

// 天工坊：owner 在 App 内提交需求，本机 worker 领取任务、修改代码并上传试包。
// 状态机与接口语义与 game 项目的 /api/v1/dev 保持一致。
const (
	devLeaseMs     int64 = 120 * 1000
	devAPKLimit          = 160 << 20
	devImageLimit        = 1 << 20
	devMessageMax        = 131072
	devMessagesMax       = 512
	devBodyDefault       = 128 << 10
	devBodyCreate        = 2 << 20
)

var devActiveStatuses = map[string]bool{
	"running": true, "waiting": true, "testing": true, "building": true,
}

var devReadOnlyResults = map[string]bool{"checked": true, "planned": true}

var devStatuses = map[string]bool{
	"running": true, "waiting": true, "testing": true, "building": true,
	"failed": true, "checked": true, "planned": true,
}

var devQuestionKinds = map[string]bool{
	"single": true, "multi": true, "text": true, "permission": true,
}

const devOwnerUsername = "lelezhangzhao"

func (s *Server) tiangongOpen() bool {
	return s.cfg != nil &&
		s.cfg.Tiangong.OwnerUsername == devOwnerUsername &&
		strings.TrimSpace(s.cfg.Tiangong.WorkerToken) != ""
}

func (s *Server) devAPKDir() string {
	if s.cfg != nil && strings.TrimSpace(s.cfg.Tiangong.APKDir) != "" {
		return s.cfg.Tiangong.APKDir
	}
	dbPath := "./data/catalog.db"
	if s.cfg != nil && s.cfg.DBPath != "" {
		dbPath = s.cfg.DBPath
	}
	return filepath.Join(filepath.Dir(dbPath), "tiangong-apks")
}

func (s *Server) devOwner(next func(http.ResponseWriter, *http.Request, string)) http.HandlerFunc {
	return s.userAuth(func(w http.ResponseWriter, r *http.Request, user string) {
		if !s.tiangongOpen() || s.cfg.Tiangong.OwnerUsername != devOwnerUsername {
			writeErr(w, http.StatusForbidden, "forbidden", "未开放")
			return
		}
		if user != s.cfg.Tiangong.OwnerUsername {
			writeErr(w, http.StatusForbidden, "forbidden", "禁止访问")
			return
		}
		next(w, r, user)
	})
}

func (s *Server) devWorker(next func(http.ResponseWriter, *http.Request)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !s.tiangongOpen() {
			writeErr(w, http.StatusForbidden, "forbidden", "未开放")
			return
		}
		token := auth.BearerToken(r.Header.Get("Authorization"))
		if token == "" || !auth.SecureEqual(token, s.cfg.Tiangong.WorkerToken) {
			writeErr(w, http.StatusUnauthorized, "unauthorized", "工作凭证无效")
			return
		}
		next(w, r)
	}
}

func writeDevJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Cache-Control", "private, no-store")
	writeJSON(w, status, v)
}

func writeDevErr(w http.ResponseWriter, status int, code, msg string) {
	w.Header().Set("Cache-Control", "private, no-store")
	writeErr(w, status, code, msg)
}

func decodeDevJSON(w http.ResponseWriter, r *http.Request, dst any, maxBytes int64) bool {
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
	dec := json.NewDecoder(r.Body)
	if err := dec.Decode(dst); err != nil {
		if strings.Contains(err.Error(), "request body too large") {
			writeDevErr(w, http.StatusRequestEntityTooLarge, "payload_too_large", "请求过大")
		} else {
			writeDevErr(w, http.StatusBadRequest, "bad_request", "请求格式错误")
		}
		return false
	}
	return true
}

func nowMs() int64 { return time.Now().UnixMilli() }

func randomHex(nBytes int) (string, error) {
	buf := make([]byte, nBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}

func randomToken(nBytes int) (string, error) {
	buf := make([]byte, nBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(buf), nil
}

func sha256Hex(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])
}

func devTrimText(raw string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	n := utf8.RuneCountInString(trimmed)
	if n < 1 || n > 8192 {
		return "", false
	}
	return trimmed, true
}

func devMaxRunes(raw string) bool {
	return utf8.RuneCountInString(raw) <= 8192
}

type devBuildView struct {
	ID     string `json:"id"`
	Sha256 string `json:"sha256"`
	Size   int64  `json:"size"`
}

type devTaskView struct {
	ID       string             `json:"id"`
	Status   string             `json:"status"`
	Messages []store.DevMessage `json:"messages"`
	Question *store.DevQuestion `json:"question"`
	Builds   []devBuildView     `json:"builds"`
}

type devTaskClaimView struct {
	devTaskView
	Image *string `json:"image"`
}

func devBuildViews(builds []store.DevBuild) []devBuildView {
	out := make([]devBuildView, 0, len(builds))
	for _, b := range builds {
		out = append(out, devBuildView{ID: b.ID, Sha256: b.Sha256, Size: b.Size})
	}
	return out
}

func devView(task *store.DevTask, builds []store.DevBuild, now int64) devTaskView {
	status := task.Status
	question := task.Question
	if devActiveStatuses[task.Status] && task.Expires <= now {
		status = "queued"
		question = nil
	}
	messages := task.Messages
	if messages == nil {
		messages = []store.DevMessage{}
	}
	return devTaskView{
		ID:       task.ID,
		Status:   status,
		Messages: messages,
		Question: question,
		Builds:   devBuildViews(builds),
	}
}

func (s *Server) devResult(task *store.DevTask) (devTaskView, error) {
	builds, err := s.store.ListDevBuilds(task.ID)
	if err != nil {
		return devTaskView{}, err
	}
	return devView(task, builds, nowMs()), nil
}

func devAppendMessage(task *store.DevTask, role, text string) bool {
	if len(task.Messages) >= devMessagesMax {
		return false
	}
	total := 0
	for _, m := range task.Messages {
		total += len(m.Text)
	}
	if total+len(text) > devMessageMax {
		return false
	}
	task.Messages = append(task.Messages, store.DevMessage{Role: role, Text: text})
	return true
}

func (s *Server) devGetTask(w http.ResponseWriter, user, taskID string) (*store.DevTask, bool) {
	task, err := s.store.GetDevTask(taskID)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			writeDevErr(w, http.StatusNotFound, "not_found", "任务不存在")
			return nil, false
		}
		writeDevErr(w, http.StatusInternalServerError, "db_error", "任务查询失败")
		return nil, false
	}
	if task.User != user {
		writeDevErr(w, http.StatusNotFound, "not_found", "任务不存在")
		return nil, false
	}
	return task, true
}

func (s *Server) devSave(w http.ResponseWriter, task *store.DevTask) bool {
	if err := s.store.SaveDevTask(task); err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "任务保存失败")
		return false
	}
	return true
}

func (s *Server) handleDevTasks(w http.ResponseWriter, r *http.Request, user string) {
	tasks, err := s.store.ListDevTasks(user)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "任务查询失败")
		return
	}
	ids := make([]string, 0, len(tasks))
	for i := range tasks {
		ids = append(ids, tasks[i].ID)
	}
	builds, err := s.store.DevBuildsByTask(ids)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "构建查询失败")
		return
	}
	now := nowMs()
	views := make([]devTaskView, 0, len(tasks))
	for i := range tasks {
		views = append(views, devView(&tasks[i], builds[tasks[i].ID], now))
	}
	online := s.devSeen.Load() > 0 && now-s.devSeen.Load() < devLeaseMs
	writeDevJSON(w, http.StatusOK, map[string]any{"online": online, "tasks": views})
}

func devCheckImage(image string) (int, string, string) {
	mime, data, found := strings.Cut(image, ";base64,")
	if !found {
		return http.StatusUnprocessableEntity, "unprocessable_entity", "图片格式错误"
	}
	if len(data) > 4*((devImageLimit+2)/3) {
		return http.StatusRequestEntityTooLarge, "payload_too_large", "图片过大"
	}
	raw, err := base64.StdEncoding.DecodeString(data)
	if err != nil {
		return http.StatusUnprocessableEntity, "unprocessable_entity", "图片编码错误"
	}
	if len(raw) > devImageLimit {
		return http.StatusRequestEntityTooLarge, "payload_too_large", "图片过大"
	}
	valid := false
	switch mime {
	case "data:image/png":
		valid = len(raw) >= 8 && string(raw[:8]) == "\x89PNG\r\n\x1a\n"
	case "data:image/jpeg":
		valid = len(raw) >= 3 && raw[0] == 0xff && raw[1] == 0xd8 && raw[2] == 0xff
	case "data:image/webp":
		valid = len(raw) >= 12 && string(raw[:4]) == "RIFF" && string(raw[8:12]) == "WEBP"
	}
	if !valid {
		return http.StatusUnprocessableEntity, "unprocessable_entity", "图片格式错误"
	}
	return 0, "", ""
}

func (s *Server) handleDevCreate(w http.ResponseWriter, r *http.Request, user string) {
	var body struct {
		Text  string  `json:"text"`
		Image *string `json:"image"`
	}
	if !decodeDevJSON(w, r, &body, devBodyCreate) {
		return
	}
	text, ok := devTrimText(body.Text)
	if !ok {
		writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "内容长度不合法")
		return
	}
	if body.Image != nil {
		if status, code, msg := devCheckImage(*body.Image); status != 0 {
			writeDevErr(w, status, code, msg)
			return
		}
	}
	id, err := randomHex(16)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "internal_error", "内部错误")
		return
	}
	task := &store.DevTask{
		ID:          id,
		User:        user,
		Status:      "queued",
		Messages:    []store.DevMessage{{Role: "user", Text: text}},
		Image:       body.Image,
		QuestionIDs: []string{},
		QueuedAt:    nowMs(),
	}
	if err := s.store.CreateDevTask(task); err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "任务创建失败")
		return
	}
	writeDevJSON(w, http.StatusOK, devView(task, nil, nowMs()))
}

func (s *Server) handleDevReply(w http.ResponseWriter, r *http.Request, user string) {
	taskID := r.PathValue("taskId")
	var body struct {
		QuestionID string `json:"question_id"`
		Text       string `json:"text"`
		Allow      *bool  `json:"allow"`
	}
	if !decodeDevJSON(w, r, &body, devBodyDefault) {
		return
	}
	if body.QuestionID == "" || len(body.QuestionID) > 128 || !devMaxRunes(body.Text) {
		writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "答复内容不合法")
		return
	}
	task, ok := s.devGetTask(w, user, taskID)
	if !ok {
		return
	}
	if task.Status != "waiting" || task.Expires <= nowMs() || task.Question == nil || task.Question.ID != body.QuestionID {
		writeDevErr(w, http.StatusConflict, "conflict", "问题已失效")
		return
	}
	permission := task.Question.Kind == "permission"
	if permission != (body.Allow != nil) || (!permission && strings.TrimSpace(body.Text) == "") {
		writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "答复类型错误")
		return
	}
	text := body.Text
	if permission && strings.TrimSpace(text) == "" {
		if *body.Allow {
			text = "允许"
		} else {
			text = "拒绝"
		}
	}
	if !devAppendMessage(task, "user", text) {
		writeDevErr(w, http.StatusRequestEntityTooLarge, "payload_too_large", "任务对话过长")
		return
	}
	task.Answer = &store.DevAnswer{QuestionID: body.QuestionID, Text: body.Text, Allow: body.Allow}
	task.Question = nil
	task.Status = "running"
	if !s.devSave(w, task) {
		return
	}
	result, err := s.devResult(task)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "构建查询失败")
		return
	}
	writeDevJSON(w, http.StatusOK, result)
}

func (s *Server) handleDevCancel(w http.ResponseWriter, r *http.Request, user string) {
	task, ok := s.devGetTask(w, user, r.PathValue("taskId"))
	if !ok {
		return
	}
	if !devActiveStatuses[task.Status] && task.Status != "queued" && task.Status != "ready" {
		writeDevErr(w, http.StatusConflict, "conflict", "不可取消")
		return
	}
	task.Status = "cancelled"
	task.Question = nil
	task.Answer = nil
	if !s.devSave(w, task) {
		return
	}
	result, err := s.devResult(task)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "构建查询失败")
		return
	}
	writeDevJSON(w, http.StatusOK, result)
}

func (s *Server) handleDevApprove(w http.ResponseWriter, r *http.Request, user string) {
	task, ok := s.devGetTask(w, user, r.PathValue("taskId"))
	if !ok {
		return
	}
	if task.Status != "ready" {
		writeDevErr(w, http.StatusConflict, "conflict", "没有待审批的构建")
		return
	}
	task.Status = "approved"
	if !s.devSave(w, task) {
		return
	}
	result, err := s.devResult(task)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "构建查询失败")
		return
	}
	writeDevJSON(w, http.StatusOK, result)
}

func (s *Server) handleDevContinue(w http.ResponseWriter, r *http.Request, user string) {
	var body struct {
		Text string `json:"text"`
	}
	if !decodeDevJSON(w, r, &body, devBodyDefault) {
		return
	}
	text, ok := devTrimText(body.Text)
	if !ok {
		writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "内容长度不合法")
		return
	}
	task, ok := s.devGetTask(w, user, r.PathValue("taskId"))
	if !ok {
		return
	}
	switch task.Status {
	case "ready", "approved", "failed", "cancelled", "checked", "planned":
	default:
		writeDevErr(w, http.StatusConflict, "conflict", "任务尚未结束")
		return
	}
	if !devAppendMessage(task, "user", text) {
		writeDevErr(w, http.StatusRequestEntityTooLarge, "payload_too_large", "任务对话过长")
		return
	}
	task.Status = "queued"
	task.QueuedAt = nowMs()
	task.LeaseHash = ""
	task.Expires = 0
	if !s.devSave(w, task) {
		return
	}
	result, err := s.devResult(task)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "构建查询失败")
		return
	}
	writeDevJSON(w, http.StatusOK, result)
}

func (s *Server) handleDevClaim(w http.ResponseWriter, r *http.Request) {
	now := nowMs()
	s.devSeen.Store(now)
	lease, err := randomToken(32)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "internal_error", "内部错误")
		return
	}
	task, err := s.store.ClaimDevTask(s.cfg.Tiangong.OwnerUsername, now, sha256Hex(lease), devLeaseMs)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "任务领取失败")
		return
	}
	if task == nil {
		writeDevJSON(w, http.StatusOK, map[string]any{"task": nil, "lease": ""})
		return
	}
	builds, err := s.store.ListDevBuilds(task.ID)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "构建查询失败")
		return
	}
	view := devView(task, builds, now)
	writeDevJSON(w, http.StatusOK, map[string]any{
		"task":  devTaskClaimView{devTaskView: view, Image: task.Image},
		"lease": lease,
	})
}

func devLeaseValid(task *store.DevTask, lease string, now int64) bool {
	if task.LeaseHash == "" || lease == "" || task.Expires <= now {
		return false
	}
	return auth.SecureEqual(task.LeaseHash, sha256Hex(lease))
}

func (s *Server) handleDevEvent(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Lease    string             `json:"lease"`
		Status   *string            `json:"status"`
		Text     *string            `json:"text"`
		Question *store.DevQuestion `json:"question"`
	}
	if !decodeDevJSON(w, r, &body, devBodyDefault) {
		return
	}
	now := nowMs()
	task, ok := s.devGetTask(w, s.cfg.Tiangong.OwnerUsername, r.PathValue("taskId"))
	if !ok {
		return
	}
	if body.Lease == "" || len(body.Lease) > 128 || !devLeaseValid(task, body.Lease, now) {
		writeDevErr(w, http.StatusConflict, "conflict", "租约无效或过期")
		return
	}
	s.devSeen.Store(now)
	if !devActiveStatuses[task.Status] {
		if task.Status == "ready" {
			task.Expires = now + devLeaseMs
		} else if task.Status == "approved" {
			task.LeaseHash = ""
			task.Expires = 0
		}
		if !s.devSave(w, task) {
			return
		}
		writeDevJSON(w, http.StatusOK, map[string]any{"status": task.Status, "answer": nil})
		return
	}
	var status *string
	if body.Status != nil {
		if !devStatuses[*body.Status] {
			writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "状态不合法")
			return
		}
		status = body.Status
	}
	var text *string
	if body.Text != nil {
		trimmed, ok := devTrimText(*body.Text)
		if !ok {
			writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "内容长度不合法")
			return
		}
		text = &trimmed
	}
	if (status != nil && *status == "waiting") != (body.Question != nil) {
		writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "等待状态必须附问题")
		return
	}
	if status != nil && (task.Status == "waiting" || task.Answer != nil) && *status != "failed" {
		writeDevErr(w, http.StatusConflict, "conflict", "请先完成问答")
		return
	}
	if status != nil && devReadOnlyResults[*status] {
		if task.Status != "running" || task.Question != nil {
			writeDevErr(w, http.StatusConflict, "conflict", "当前不能结束只读任务")
			return
		}
		if text == nil {
			writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "缺少只读任务结果")
			return
		}
	}
	if body.Question != nil {
		q := body.Question
		if q.ID == "" || len(q.ID) > 128 || !devQuestionKinds[q.Kind] {
			writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "问题格式错误")
			return
		}
		qText, ok := devTrimText(q.Text)
		if !ok || len(q.Options) > 32 {
			writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "问题格式错误")
			return
		}
		options := make([]string, 0, len(q.Options))
		for _, opt := range q.Options {
			if len(opt) < 1 || utf8.RuneCountInString(opt) > 256 {
				writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "选项不合法")
				return
			}
			options = append(options, opt)
		}
		if (q.Kind == "single" || q.Kind == "multi") && len(options) == 0 {
			writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "缺少选项")
			return
		}
		for _, id := range task.QuestionIDs {
			if id == q.ID {
				writeDevErr(w, http.StatusConflict, "conflict", "问题编号重复")
				return
			}
		}
		task.QuestionIDs = append(task.QuestionIDs, q.ID)
		q.Text = qText
		q.Options = options
		task.Question = q
		if !devAppendMessage(task, "assistant", q.Text) {
			writeDevErr(w, http.StatusRequestEntityTooLarge, "payload_too_large", "任务对话过长")
			return
		}
	}
	if text != nil && (body.Question == nil || *text != body.Question.Text) {
		if !devAppendMessage(task, "assistant", *text) {
			writeDevErr(w, http.StatusRequestEntityTooLarge, "payload_too_large", "任务对话过长")
			return
		}
	}
	if status != nil {
		task.Status = *status
	}
	if task.Status == "failed" {
		task.Question = nil
		task.Answer = nil
	}
	answer := task.Answer
	task.Answer = nil
	if devReadOnlyResults[task.Status] {
		task.LeaseHash = ""
		task.Expires = 0
	} else {
		task.Expires = now + devLeaseMs
	}
	if !s.devSave(w, task) {
		return
	}
	writeDevJSON(w, http.StatusOK, map[string]any{"status": task.Status, "answer": answer})
}

func (s *Server) devUploadTask(w http.ResponseWriter, taskID, lease string) (*store.DevTask, bool) {
	owner := s.cfg.Tiangong.OwnerUsername
	task, err := s.store.GetDevTask(taskID)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			writeDevErr(w, http.StatusNotFound, "not_found", "任务不存在")
			return nil, false
		}
		writeDevErr(w, http.StatusInternalServerError, "db_error", "任务查询失败")
		return nil, false
	}
	if task.User != owner {
		writeDevErr(w, http.StatusNotFound, "not_found", "任务不存在")
		return nil, false
	}
	if !devLeaseValid(task, lease, nowMs()) {
		writeDevErr(w, http.StatusConflict, "conflict", "租约无效或过期")
		return nil, false
	}
	if !devActiveStatuses[task.Status] || task.Answer != nil {
		writeDevErr(w, http.StatusConflict, "conflict", "当前不能上传")
		return nil, false
	}
	return task, true
}

func (s *Server) handleDevApk(w http.ResponseWriter, r *http.Request) {
	taskID := r.PathValue("taskId")
	lease := r.Header.Get("X-Lease")
	if len(lease) > 128 {
		writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "租约格式错误")
		return
	}
	if _, ok := s.devUploadTask(w, taskID, lease); !ok {
		return
	}
	dir := s.devAPKDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		writeDevErr(w, http.StatusInternalServerError, "internal_error", "安装包目录不可用")
		return
	}
	tmp, err := os.CreateTemp(dir, ".upload-*")
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "internal_error", "安装包暂存失败")
		return
	}
	tmpPath := tmp.Name()
	defer func() {
		_ = tmp.Close()
		_ = os.Remove(tmpPath)
	}()
	digest := sha256.New()
	var size int64
	head := make([]byte, 0, 4)
	buf := make([]byte, 256*1024)
	for {
		n, readErr := r.Body.Read(buf)
		if n > 0 {
			size += int64(n)
			if size > devAPKLimit {
				writeDevErr(w, http.StatusRequestEntityTooLarge, "payload_too_large", "安装包过大")
				return
			}
			if len(head) < 4 {
				need := 4 - len(head)
				if need > n {
					need = n
				}
				head = append(head, buf[:need]...)
			}
			digest.Write(buf[:n])
			if _, err := tmp.Write(buf[:n]); err != nil {
				writeDevErr(w, http.StatusInternalServerError, "internal_error", "安装包写入失败")
				return
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			writeDevErr(w, http.StatusBadRequest, "bad_request", "上传中断")
			return
		}
	}
	if string(head) != "PK\x03\x04" {
		writeDevErr(w, http.StatusUnprocessableEntity, "unprocessable_entity", "安装包格式错误")
		return
	}
	if err := tmp.Close(); err != nil {
		writeDevErr(w, http.StatusInternalServerError, "internal_error", "安装包写入失败")
		return
	}
	// 发布前重新校验租约与状态，避免传输期间任务被取消或租约过期。
	task, ok := s.devUploadTask(w, taskID, lease)
	if !ok {
		return
	}
	id, err := randomHex(16)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "internal_error", "内部错误")
		return
	}
	finalPath := filepath.Join(dir, id+".apk")
	if err := os.Rename(tmpPath, finalPath); err != nil {
		writeDevErr(w, http.StatusInternalServerError, "internal_error", "安装包保存失败")
		return
	}
	now := nowMs()
	build := &store.DevBuild{ID: id, TaskID: taskID, Sha256: hex.EncodeToString(digest.Sum(nil)), Size: size, CreatedAt: now}
	task.Status = "ready"
	task.Expires = now + devLeaseMs
	if err := s.store.PublishDevBuild(task, build); err != nil {
		_ = os.Remove(finalPath)
		writeDevErr(w, http.StatusInternalServerError, "db_error", "构建记录保存失败")
		return
	}
	result, err := s.devResult(task)
	if err != nil {
		writeDevErr(w, http.StatusInternalServerError, "db_error", "构建查询失败")
		return
	}
	writeDevJSON(w, http.StatusOK, result)
}

func (s *Server) handleDevDownload(w http.ResponseWriter, r *http.Request, user string) {
	buildID := r.PathValue("buildId")
	if buildID == "" || strings.Contains(buildID, "/") || strings.Contains(buildID, "..") {
		writeDevErr(w, http.StatusNotFound, "not_found", "构建不存在")
		return
	}
	build, err := s.store.GetDevBuild(buildID)
	if err != nil {
		writeDevErr(w, http.StatusNotFound, "not_found", "构建不存在")
		return
	}
	task, err := s.store.GetDevTask(build.TaskID)
	if err != nil || task.User != user {
		writeDevErr(w, http.StatusNotFound, "not_found", "构建不存在")
		return
	}
	path := filepath.Join(s.devAPKDir(), build.ID+".apk")
	f, err := os.Open(path)
	if err != nil {
		writeDevErr(w, http.StatusNotFound, "not_found", "安装包不存在")
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || info.IsDir() {
		writeDevErr(w, http.StatusNotFound, "not_found", "安装包不存在")
		return
	}
	w.Header().Set("Content-Type", "application/vnd.android.package-archive")
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("Content-Disposition", `attachment; filename="`+build.ID+`.apk"`)
	http.ServeContent(w, r, build.ID+".apk", info.ModTime(), f)
}
