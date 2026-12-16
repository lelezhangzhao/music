package model

type Track struct {
	ID       string   `json:"id"`
	RID      string   `json:"rid,omitempty"`
	Title    string   `json:"title"`
	Artist   string   `json:"artist"`
	Album    string   `json:"album,omitempty"`
	Ext      string   `json:"ext"`
	Size     int64    `json:"size"`
	Mtime    int64    `json:"mtime"`
	Duration float64  `json:"duration,omitempty"`
	Lang     string   `json:"lang,omitempty"`
	Category string   `json:"category,omitempty"`
	Artists  []string `json:"artists,omitempty"`
	Composer string   `json:"composer,omitempty"`
	Genre    string   `json:"genre,omitempty"`
	Year     int      `json:"year,omitempty"`
	Tags     []string `json:"tags,omitempty"`
}

type PeerCandidate struct {
	Address  string `json:"address"`
	Family   string `json:"family"`
	Protocol string `json:"protocol"`
	Source   string `json:"source"`
}

type ICEServer struct {
	URLs       []string `json:"urls"`
	Username   string   `json:"username,omitempty"`
	Credential string   `json:"credential,omitempty"`
}

type AgentConfigResponse struct {
	AgentID          string      `json:"agent_id"`
	ICEServers       []ICEServer `json:"ice_servers"`
	HeartbeatSec     int         `json:"heartbeat_sec"`
	ProbeIntervalSec int         `json:"probe_interval_sec"`
}
