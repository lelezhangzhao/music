package server

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"music-server/internal/auth"
	"music-server/internal/config"
	"music-server/internal/signal"
	"music-server/internal/store"
)

type devTestEnv struct {
	s        *Server
	st       *store.Store
	apkDir   string
	ownerTok string
	otherTok string
	worker   string
}

func newDevTestEnv(t *testing.T) *devTestEnv {
	t.Helper()
	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	apkDir := t.TempDir()
	cfg := &config.Config{
		JWTSecret:   "test-secret",
		TokenTTLSec: 3600,
		Agents:      []config.AgentConfig{{ID: "home-music"}},
		Users: []config.UserConfig{
			{Username: "lelezhangzhao", Password: "secret"},
			{Username: "alice", Password: "secret"},
		},
		Tiangong: config.TiangongConfig{
			OwnerUsername: "lelezhangzhao",
			WorkerToken:   "worker-secret",
			APKDir:        apkDir,
		},
	}
	s := New(cfg, st, signal.NewHub([]string{"home-music"}))
	tm := auth.NewTokenManager("test-secret")
	ownerTok, _, err := tm.Issue("lelezhangzhao", time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	otherTok, _, err := tm.Issue("alice", time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	return &devTestEnv{s: s, st: st, apkDir: apkDir, ownerTok: ownerTok, otherTok: otherTok, worker: "worker-secret"}
}

func (e *devTestEnv) do(method, path, token, body string, headers map[string]string) *httptest.ResponseRecorder {
	var reader *strings.Reader
	if body != "" {
		reader = strings.NewReader(body)
	} else {
		reader = strings.NewReader("")
	}
	req := httptest.NewRequest(method, path, reader)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rr := httptest.NewRecorder()
	e.s.Handler().ServeHTTP(rr, req)
	return rr
}

func decodeDevResp(t *testing.T, rr *httptest.ResponseRecorder) map[string]any {
	t.Helper()
	var out map[string]any
	if err := json.Unmarshal(rr.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode response %q: %v", rr.Body.String(), err)
	}
	return out
}

func TestDevRequiresOwnerAndConfig(t *testing.T) {
	e := newDevTestEnv(t)
	if rr := e.do("GET", "/api/v1/dev/tasks", e.otherTok, "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("other user status = %d, want 403", rr.Code)
	}
	if rr := e.do("GET", "/api/v1/dev/tasks", "", "", nil); rr.Code != http.StatusUnauthorized {
		t.Fatalf("anonymous status = %d, want 401", rr.Code)
	}
	if rr := e.do("GET", "/api/v1/dev/tasks", e.ownerTok, "", nil); rr.Code != http.StatusOK {
		t.Fatalf("owner status = %d, want 200", rr.Code)
	}

	closed := newDevTestEnv(t)
	closed.s.cfg.Tiangong.WorkerToken = ""
	if rr := closed.do("GET", "/api/v1/dev/tasks", closed.ownerTok, "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("disabled status = %d, want 403", rr.Code)
	}
	if rr := closed.do("POST", "/api/v1/dev/worker/claim", "anything", "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("disabled worker status = %d, want 403", rr.Code)
	}
}

func TestDevFlowCreateClaimQuestionReplyUpload(t *testing.T) {
	e := newDevTestEnv(t)

	// 非 owner worker token 无效。
	if rr := e.do("POST", "/api/v1/dev/worker/claim", "wrong", "", nil); rr.Code != http.StatusUnauthorized {
		t.Fatalf("bad worker token status = %d, want 401", rr.Code)
	}

	rr := e.do("POST", "/api/v1/dev/tasks", e.ownerTok, `{"text":"把标题改短一点"}`, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("create status = %d, body=%s", rr.Code, rr.Body.String())
	}
	created := decodeDevResp(t, rr)
	taskID, _ := created["id"].(string)
	if created["status"] != "queued" || taskID == "" {
		t.Fatalf("unexpected create payload: %v", created)
	}

	// 列表：在线状态为 false（从未有 worker 领取）。
	list := decodeDevResp(t, e.do("GET", "/api/v1/dev/tasks", e.ownerTok, "", nil))
	if list["online"] != false {
		t.Fatalf("online = %v, want false", list["online"])
	}
	if tasks, _ := list["tasks"].([]any); len(tasks) != 1 {
		t.Fatalf("tasks len = %d, want 1", len(tasks))
	}

	// worker 领取。
	claim := e.do("POST", "/api/v1/dev/worker/claim", e.worker, "", nil)
	if claim.Code != http.StatusOK {
		t.Fatalf("claim status = %d, body=%s", claim.Code, claim.Body.String())
	}
	claimBody := decodeDevResp(t, claim)
	lease, _ := claimBody["lease"].(string)
	task, _ := claimBody["task"].(map[string]any)
	if lease == "" || task == nil || task["id"] != taskID || task["status"] != "running" {
		t.Fatalf("unexpected claim: %s", claim.Body.String())
	}
	// 队列已空。
	empty := decodeDevResp(t, e.do("POST", "/api/v1/dev/worker/claim", e.worker, "", nil))
	if empty["task"] != nil || empty["lease"] != "" {
		t.Fatalf("expected empty claim, got %v", empty)
	}
	// 领取后列表 online 应为 true。
	list = decodeDevResp(t, e.do("GET", "/api/v1/dev/tasks", e.ownerTok, "", nil))
	if list["online"] != true {
		t.Fatalf("online = %v, want true", list["online"])
	}

	ev := `{"lease":"` + lease + `","status":"waiting","question":{"id":"q1","kind":"single","text":"选哪个风格","options":["简洁","活泼"]}}`
	rr = e.do("POST", "/api/v1/dev/worker/"+taskID+"/event", e.worker, ev, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("event waiting status = %d, body=%s", rr.Code, rr.Body.String())
	}
	if got := decodeDevResp(t, rr); got["status"] != "waiting" || got["answer"] != nil {
		t.Fatalf("event waiting payload = %v", got)
	}

	// 用户视图出现 question。
	view := decodeDevResp(t, e.do("GET", "/api/v1/dev/tasks", e.ownerTok, "", nil))
	firstTask := view["tasks"].([]any)[0].(map[string]any)
	q, _ := firstTask["question"].(map[string]any)
	if q == nil || q["id"] != "q1" {
		t.Fatalf("question missing: %v", firstTask)
	}

	// 用户答复：question_id 不匹配 409；类型不对 422；正确答复 200 running。
	if rr := e.do("POST", "/api/v1/dev/tasks/"+taskID+"/reply", e.ownerTok, `{"question_id":"bad","text":"简洁"}`, nil); rr.Code != http.StatusConflict {
		t.Fatalf("wrong question id status = %d, want 409", rr.Code)
	}
	if rr := e.do("POST", "/api/v1/dev/tasks/"+taskID+"/reply", e.ownerTok, `{"question_id":"q1","text":"简洁","allow":true}`, nil); rr.Code != http.StatusUnprocessableEntity {
		t.Fatalf("unexpected allow status = %d, want 422", rr.Code)
	}
	rr = e.do("POST", "/api/v1/dev/tasks/"+taskID+"/reply", e.ownerTok, `{"question_id":"q1","text":"简洁"}`, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("reply status = %d, body=%s", rr.Code, rr.Body.String())
	}
	if got := decodeDevResp(t, rr); got["status"] != "running" || got["question"] != nil {
		t.Fatalf("reply payload = %v", got)
	}
	// 问题编号重复应被拒绝（任务已恢复 running）。
	dup := `{"lease":"` + lease + `","status":"waiting","question":{"id":"q1","kind":"text","text":"再次确认"}}`
	if rr := e.do("POST", "/api/v1/dev/worker/"+taskID+"/event", e.worker, dup, nil); rr.Code != http.StatusConflict {
		t.Fatalf("duplicate question status = %d, want 409", rr.Code)
	}

	// worker 心跳取回答复（只交付一次）。
	rr = e.do("POST", "/api/v1/dev/worker/"+taskID+"/event", e.worker, `{"lease":"`+lease+`"}`, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("heartbeat status = %d, body=%s", rr.Code, rr.Body.String())
	}
	got := decodeDevResp(t, rr)
	answer, _ := got["answer"].(map[string]any)
	if got["status"] != "running" || answer == nil || answer["question_id"] != "q1" || answer["text"] != "简洁" {
		t.Fatalf("heartbeat answer = %v", got)
	}
	again := decodeDevResp(t, e.do("POST", "/api/v1/dev/worker/"+taskID+"/event", e.worker, `{"lease":"`+lease+`"}`, nil))
	if again["answer"] != nil {
		t.Fatalf("answer delivered twice: %v", again)
	}

	// 上传试包。
	payload := "PK\x03\x04" + strings.Repeat("apk-data-", 100)
	sum := sha256.Sum256([]byte(payload))
	req := httptest.NewRequest(http.MethodPost, "/api/v1/dev/worker/"+taskID+"/apk", strings.NewReader(payload))
	req.Header.Set("Authorization", "Bearer "+e.worker)
	req.Header.Set("X-Lease", lease)
	rr = httptest.NewRecorder()
	e.s.Handler().ServeHTTP(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("apk upload status = %d, body=%s", rr.Code, rr.Body.String())
	}
	up := decodeDevResp(t, rr)
	if up["status"] != "ready" {
		t.Fatalf("after upload status = %v", up["status"])
	}
	builds, _ := up["builds"].([]any)
	if len(builds) != 1 {
		t.Fatalf("builds len = %d, want 1", len(builds))
	}
	build := builds[0].(map[string]any)
	buildID, _ := build["id"].(string)
	if build["sha256"] != hex.EncodeToString(sum[:]) {
		t.Fatalf("sha256 = %v", build["sha256"])
	}
	fileBytes, err := os.ReadFile(e.apkDir + "/" + buildID + ".apk")
	if err != nil || string(fileBytes) != payload {
		t.Fatalf("stored apk mismatch: %v", err)
	}

	// 下载（仅 owner）。
	if rr := e.do("GET", "/api/v1/dev/builds/"+buildID+"/download", e.otherTok, "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("other download status = %d, want 403", rr.Code)
	}
	rr = e.do("GET", "/api/v1/dev/builds/"+buildID+"/download", e.ownerTok, "", nil)
	if rr.Code != http.StatusOK || rr.Body.String() != payload {
		t.Fatalf("download status = %d, len = %d", rr.Code, rr.Body.Len())
	}

	// 验收并申请发布；租约只交付一次。
	rr = e.do("POST", "/api/v1/dev/tasks/"+taskID+"/approve", e.ownerTok, "", nil)
	if rr.Code != http.StatusOK || decodeDevResp(t, rr)["status"] != "approved" {
		t.Fatalf("approve status = %d, body=%s", rr.Code, rr.Body.String())
	}
	rr = e.do("POST", "/api/v1/dev/worker/"+taskID+"/event", e.worker, `{"lease":"`+lease+`"}`, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("event after approve status = %d", rr.Code)
	}
	if got := decodeDevResp(t, rr); got["status"] != "approved" || got["answer"] != nil {
		t.Fatalf("event after approve = %v", got)
	}
	if rr := e.do("POST", "/api/v1/dev/worker/"+taskID+"/event", e.worker, `{"lease":"`+lease+`"}`, nil); rr.Code != http.StatusConflict {
		t.Fatalf("replay after approve status = %d, want 409", rr.Code)
	}

	// 继续修改 → queued → worker 再领取，对话保留。
	rr = e.do("POST", "/api/v1/dev/tasks/"+taskID+"/continue", e.ownerTok, `{"text":"再把颜色换一下"}`, nil)
	if rr.Code != http.StatusOK || decodeDevResp(t, rr)["status"] != "queued" {
		t.Fatalf("continue status = %d, body=%s", rr.Code, rr.Body.String())
	}
	claim2 := decodeDevResp(t, e.do("POST", "/api/v1/dev/worker/claim", e.worker, "", nil))
	task2, _ := claim2["task"].(map[string]any)
	if task2 == nil || task2["id"] != taskID {
		t.Fatalf("re-claim failed: %v", claim2)
	}
	msgs, _ := task2["messages"].([]any)
	if len(msgs) < 4 {
		t.Fatalf("messages len = %d, want >= 4", len(msgs))
	}
	last := msgs[len(msgs)-1].(map[string]any)
	if last["role"] != "user" || last["text"] != "再把颜色换一下" {
		t.Fatalf("last message = %v", last)
	}
}

func TestDevReadOnlyResultsAndCancelAndLeaseExpiry(t *testing.T) {
	e := newDevTestEnv(t)

	mk := func(text string) (string, string) {
		rr := e.do("POST", "/api/v1/dev/tasks", e.ownerTok, `{"text":"`+text+`"}`, nil)
		if rr.Code != http.StatusOK {
			t.Fatalf("create status = %d", rr.Code)
		}
		id := decodeDevResp(t, rr)["id"].(string)
		claim := decodeDevResp(t, e.do("POST", "/api/v1/dev/worker/claim", e.worker, "", nil))
		return id, claim["lease"].(string)
	}

	// checked 只读结果：必须 running + 有 text；结束后清租约。
	id, lease := mk("检查一下")
	if rr := e.do("POST", "/api/v1/dev/worker/"+id+"/event", e.worker, `{"lease":"`+lease+`","status":"checked"}`, nil); rr.Code != http.StatusUnprocessableEntity {
		t.Fatalf("checked without text status = %d, want 422", rr.Code)
	}
	rr := e.do("POST", "/api/v1/dev/worker/"+id+"/event", e.worker, `{"lease":"`+lease+`","status":"checked","text":"自检通过"}`, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("checked status = %d, body=%s", rr.Code, rr.Body.String())
	}
	if got := decodeDevResp(t, rr); got["status"] != "checked" {
		t.Fatalf("checked payload = %v", got)
	}
	if rr := e.do("POST", "/api/v1/dev/worker/"+id+"/event", e.worker, `{"lease":"`+lease+`"}`, nil); rr.Code != http.StatusConflict {
		t.Fatalf("event after checked status = %d, want 409", rr.Code)
	}

	// failed：清除问题与答复，保留 failed 状态。
	id2, lease2 := mk("会失败的任务")
	qev := `{"lease":"` + lease2 + `","status":"waiting","question":{"id":"q1","kind":"text","text":"补充说明"}}`
	if rr := e.do("POST", "/api/v1/dev/worker/"+id2+"/event", e.worker, qev, nil); rr.Code != http.StatusOK {
		t.Fatalf("waiting status = %d, body=%s", rr.Code, rr.Body.String())
	}
	// waiting 时禁止非 failed 状态变更。
	if rr := e.do("POST", "/api/v1/dev/worker/"+id2+"/event", e.worker, `{"lease":"`+lease2+`","status":"testing","text":"x"}`, nil); rr.Code != http.StatusConflict {
		t.Fatalf("status while waiting = %d, want 409", rr.Code)
	}
	rr = e.do("POST", "/api/v1/dev/worker/"+id2+"/event", e.worker, `{"lease":"`+lease2+`","status":"failed","text":"做不了"}`, nil)
	if rr.Code != http.StatusOK || decodeDevResp(t, rr)["status"] != "failed" {
		t.Fatalf("failed status = %d, body=%s", rr.Code, rr.Body.String())
	}
	// failed 后用户可继续修改。
	if rr := e.do("POST", "/api/v1/dev/tasks/"+id2+"/continue", e.ownerTok, `{"text":"换一种做法"}`, nil); rr.Code != http.StatusOK {
		t.Fatalf("continue after failed status = %d, body=%s", rr.Code, rr.Body.String())
	}

	// 租约过期：活动任务在用户视图中显示 queued，worker 事件被拒绝。
	id3, lease3 := mk("租约过期测试")
	task3, err := e.st.GetDevTask(id3)
	if err != nil {
		t.Fatal(err)
	}
	task3.Expires = nowMs() - 1000
	if err := e.st.SaveDevTask(task3); err != nil {
		t.Fatal(err)
	}
	if rr := e.do("POST", "/api/v1/dev/worker/"+id3+"/event", e.worker, `{"lease":"`+lease3+`"}`, nil); rr.Code != http.StatusConflict {
		t.Fatalf("expired lease status = %d, want 409", rr.Code)
	}
	list := decodeDevResp(t, e.do("GET", "/api/v1/dev/tasks", e.ownerTok, "", nil))
	found := false
	for _, raw := range list["tasks"].([]any) {
		task := raw.(map[string]any)
		if task["id"] == id3 {
			found = true
			if task["status"] != "queued" || task["question"] != nil {
				t.Fatalf("expired active task view = %v", task)
			}
		}
	}
	if !found {
		t.Fatal("expired task missing from list")
	}
	// 过期任务可被重新领取，并取消。
	reclaim := decodeDevResp(t, e.do("POST", "/api/v1/dev/worker/claim", e.worker, "", nil))
	if t2, _ := reclaim["task"].(map[string]any); t2 == nil || t2["id"] != id3 {
		t.Fatalf("reclaim expired task failed: %v", reclaim)
	}
	rr = e.do("POST", "/api/v1/dev/tasks/"+id3+"/cancel", e.ownerTok, "", nil)
	if rr.Code != http.StatusOK || decodeDevResp(t, rr)["status"] != "cancelled" {
		t.Fatalf("cancel status = %d, body=%s", rr.Code, rr.Body.String())
	}
	if rr := e.do("POST", "/api/v1/dev/tasks/"+id3+"/approve", e.ownerTok, "", nil); rr.Code != http.StatusConflict {
		t.Fatalf("approve cancelled status = %d, want 409", rr.Code)
	}

	// 非 owner 访问任意任务接口被拒绝。
	if rr := e.do("POST", "/api/v1/dev/tasks/"+id3+"/cancel", e.otherTok, "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("other user cancel status = %d, want 403", rr.Code)
	}
}

func TestDevImageValidationAndBodyLimit(t *testing.T) {
	e := newDevTestEnv(t)
	// 非法图片格式。
	if rr := e.do("POST", "/api/v1/dev/tasks", e.ownerTok, `{"text":"带图","image":"data:image/png;base64,bm90cG5n"}`, nil); rr.Code != http.StatusUnprocessableEntity {
		t.Fatalf("bad image status = %d, want 422", rr.Code)
	}
	// 合法 1x1 PNG。
	if rr := e.do("POST", "/api/v1/dev/tasks", e.ownerTok, `{"text":"带图","image":"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="}`, nil); rr.Code != http.StatusOK {
		t.Fatalf("valid image status = %d, body=%s", rr.Code, rr.Body.String())
	}
	// 超出 2MB 的请求体。
	big := `{"text":"` + strings.Repeat("a", devBodyCreate+10) + `"}`
	if rr := e.do("POST", "/api/v1/dev/tasks", e.ownerTok, big, nil); rr.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized create status = %d, want 413", rr.Code)
	}
}
