package control

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"music-agent/internal/model"
)

type Client struct {
	baseURL string
	agentID string
	token   string
	http    *http.Client
}

func New(baseURL, agentID, token string) *Client {
	return &Client{
		baseURL: strings.TrimRight(baseURL, "/"),
		agentID: agentID,
		token:   token,
		http:    &http.Client{Timeout: 90 * time.Second},
	}
}

func (c *Client) AgentID() string { return c.agentID }

func (c *Client) SignalURL() (string, error) {
	u, err := url.Parse(c.baseURL)
	if err != nil {
		return "", err
	}
	switch u.Scheme {
	case "http":
		u.Scheme = "ws"
	case "https":
		u.Scheme = "wss"
	default:
		return "", fmt.Errorf("unsupported scheme %q", u.Scheme)
	}
	u.Path = strings.TrimRight(u.Path, "/") + "/ws/signal"
	u.RawPath = ""
	q := u.Query()
	q.Set("role", "agent")
	q.Set("agent_id", c.agentID)
	q.Set("token", c.token)
	u.RawQuery = q.Encode()
	return u.String(), nil
}

func (c *Client) do(ctx context.Context, method, path string, body any, out any) error {
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+path, reader)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode >= 300 {
		msg := strings.TrimSpace(string(data))
		if len(msg) > 300 {
			msg = msg[:300]
		}
		return fmt.Errorf("%s %s: HTTP %d %s", method, path, resp.StatusCode, msg)
	}
	if out != nil && len(data) > 0 {
		if err := json.Unmarshal(data, out); err != nil {
			return fmt.Errorf("decode %s response: %w", path, err)
		}
	}
	return nil
}

func (c *Client) FetchConfig(ctx context.Context) (*model.AgentConfigResponse, error) {
	var out model.AgentConfigResponse
	if err := c.do(ctx, http.MethodGet, "/api/v1/agent/config", nil, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

type heartbeatBody struct {
	LibraryVersion   int64                 `json:"library_version"`
	PublicCandidates []model.PeerCandidate `json:"public_candidates"`
	NatType          string                `json:"nat_type,omitempty"`
}

func (c *Client) Heartbeat(ctx context.Context, version int64, candidates []model.PeerCandidate, natType string) error {
	if candidates == nil {
		candidates = []model.PeerCandidate{}
	}
	return c.do(ctx, http.MethodPost, "/api/v1/agent/heartbeat", heartbeatBody{
		LibraryVersion:   version,
		PublicCandidates: candidates,
		NatType:          natType,
	}, nil)
}

type syncBody struct {
	Version int64         `json:"version"`
	Reset   bool          `json:"reset"`
	Tracks  []model.Track `json:"tracks"`
	Removed []string      `json:"removed,omitempty"`
}

func (c *Client) Sync(ctx context.Context, version int64, reset bool, tracks []model.Track, removed []string) error {
	if tracks == nil {
		tracks = []model.Track{}
	}
	return c.do(ctx, http.MethodPost, "/api/v1/agent/library/sync", syncBody{
		Version: version,
		Reset:   reset,
		Tracks:  tracks,
		Removed: removed,
	}, nil)
}
