package peer

import (
	"context"
	"fmt"
	"net"
	"strings"
	"time"

	"github.com/pion/webrtc/v4"

	"music-agent/internal/model"
)

func toPionICEServers(list []model.ICEServer) []webrtc.ICEServer {
	out := make([]webrtc.ICEServer, 0, len(list))
	for _, s := range list {
		if len(s.URLs) == 0 {
			continue
		}
		srv := webrtc.ICEServer{URLs: s.URLs}
		if s.Username != "" {
			srv.Username = s.Username
			srv.Credential = s.Credential
			srv.CredentialType = webrtc.ICECredentialTypePassword
		}
		out = append(out, srv)
	}
	return out
}

// directICEServers strips TURN/TURNS URLs so that STUN-only probing never
// consumes TURN relay ports or relay bandwidth.
func directICEServers(list []model.ICEServer) []model.ICEServer {
	out := make([]model.ICEServer, 0, len(list))
	for _, s := range list {
		var urls []string
		for _, u := range s.URLs {
			lower := strings.ToLower(strings.TrimSpace(u))
			if strings.HasPrefix(lower, "turn:") || strings.HasPrefix(lower, "turns:") {
				continue
			}
			urls = append(urls, u)
		}
		if len(urls) == 0 {
			continue
		}
		srv := model.ICEServer{URLs: urls}
		if !hasTURNURL(s.URLs) {
			srv.Username = s.Username
			srv.Credential = s.Credential
		}
		out = append(out, srv)
	}
	return out
}

func hasTURNURL(urls []string) bool {
	for _, u := range urls {
		lower := strings.ToLower(strings.TrimSpace(u))
		if strings.HasPrefix(lower, "turn:") || strings.HasPrefix(lower, "turns:") {
			return true
		}
	}
	return false
}

// stunURLs extracts STUN/STUNS URLs from the configured ICE servers.
func stunURLs(list []model.ICEServer) []string {
	var out []string
	for _, s := range list {
		for _, u := range s.URLs {
			lower := strings.ToLower(strings.TrimSpace(u))
			if strings.HasPrefix(lower, "stun:") || strings.HasPrefix(lower, "stuns:") {
				out = append(out, u)
			}
		}
	}
	return out
}

// publicSTUNServers provides extra destinations for NAT classification so the
// agent can compare mapped ports even when the control plane only supplies a
// single STUN URL. Unreachable servers simply time out.
var publicSTUNServers = []string{
	"stun:stun.qq.com:3478",
	"stun:stun.l.google.com:19302",
}

// virtualInterfacePrefixes 容器/虚拟机常见虚拟网卡前缀，
// 这些接口的地址无法被远端直连，不应作为 ICE 候选暴露。
var virtualInterfacePrefixes = []string{
	"docker", "br-", "veth", "virbr", "podman", "lxc", "lxd", "incus",
	"cni", "cali", "cilium", "flannel", "vxlan", "kube",
	"vmnet", "vboxnet",
}

func shouldUseICEInterface(name string) bool {
	lower := strings.ToLower(name)
	for _, prefix := range virtualInterfacePrefixes {
		if strings.HasPrefix(lower, prefix) {
			return false
		}
	}
	return true
}

func newPeerConnection(ice []model.ICEServer) (*webrtc.PeerConnection, error) {
	var se webrtc.SettingEngine
	se.SetIncludeLoopbackCandidate(true)
	se.SetInterfaceFilter(shouldUseICEInterface)
	api := webrtc.NewAPI(webrtc.WithSettingEngine(se))
	return api.NewPeerConnection(webrtc.Configuration{ICEServers: toPionICEServers(ice)})
}

// Probe gathers ICE candidates and returns the public (srflx/relay) addresses
// that the app can use as the "local proxy IP" hint.
func Probe(ctx context.Context, ice []model.ICEServer) []model.PeerCandidate {
	pc, err := newPeerConnection(ice)
	if err != nil {
		return nil
	}
	defer pc.Close()
	if _, err := pc.CreateDataChannel("probe", nil); err != nil {
		return nil
	}
	offer, err := pc.CreateOffer(nil)
	if err != nil {
		return nil
	}
	gathered := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(offer); err != nil {
		return nil
	}
	select {
	case <-gathered:
	case <-time.After(6 * time.Second):
	case <-ctx.Done():
	}
	ld := pc.LocalDescription()
	if ld == nil {
		return nil
	}
	return ParseCandidates(ld.SDP)
}

// ProbeNAT classifies the local NAT behavior using STUN-only servers:
//
//	no srflx candidate      -> "blocked"
//	multiple mapped ports   -> "symmetric"
//	single stable mapped port -> "cone"
//	no STUN URLs / failure  -> "unknown"
func ProbeNAT(ctx context.Context, urls []string, timeout time.Duration) string {
	if len(urls) == 0 {
		return "unknown"
	}
	if timeout <= 0 {
		timeout = 4 * time.Second
	}
	pc, err := newPeerConnection([]model.ICEServer{{URLs: urls}})
	if err != nil {
		return "unknown"
	}
	defer pc.Close()
	if _, err := pc.CreateDataChannel("nat", nil); err != nil {
		return "unknown"
	}
	offer, err := pc.CreateOffer(nil)
	if err != nil {
		return "unknown"
	}
	gathered := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(offer); err != nil {
		return "unknown"
	}
	select {
	case <-gathered:
	case <-time.After(timeout):
	case <-ctx.Done():
	}
	ld := pc.LocalDescription()
	if ld == nil {
		return "unknown"
	}
	ports := parseSrflxPorts(ld.SDP)
	if len(ports) == 0 {
		return "blocked"
	}
	if len(ports) > 1 {
		return "symmetric"
	}
	return "cone"
}

// ProbeNATForICE classifies NAT using STUN URLs from ice plus public STUN
// fallbacks so mapped ports can be compared across destinations.
func ProbeNATForICE(ctx context.Context, ice []model.ICEServer, timeout time.Duration) string {
	urls := stunURLs(ice)
	seen := make(map[string]bool, len(urls))
	for _, u := range urls {
		seen[strings.ToLower(u)] = true
	}
	for _, u := range publicSTUNServers {
		if !seen[strings.ToLower(u)] {
			urls = append(urls, u)
			seen[strings.ToLower(u)] = true
		}
	}
	return ProbeNAT(ctx, urls, timeout)
}

func parseSrflxPorts(sdp string) map[string]struct{} {
	ports := map[string]struct{}{}
	for _, rawLine := range strings.Split(sdp, "\n") {
		line := strings.TrimSpace(rawLine)
		line = strings.TrimPrefix(line, "a=")
		if !strings.HasPrefix(line, "candidate:") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 8 || fields[6] != "typ" || fields[7] != "srflx" {
			continue
		}
		if net.ParseIP(fields[4]) == nil {
			continue
		}
		ports[fields[5]] = struct{}{}
	}
	return ports
}

// candidateTypeSummary counts ICE candidate types in an SDP for diagnostics logs.
func candidateTypeSummary(sdp string) string {
	counts := map[string]int{}
	for _, rawLine := range strings.Split(sdp, "\n") {
		line := strings.TrimSpace(rawLine)
		line = strings.TrimPrefix(line, "a=")
		if !strings.HasPrefix(line, "candidate:") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 8 || fields[6] != "typ" {
			continue
		}
		counts[fields[7]]++
	}
	if len(counts) == 0 {
		return "none"
	}
	parts := make([]string, 0, len(counts))
	for _, typ := range []string{"host", "srflx", "prflx", "relay"} {
		if n := counts[typ]; n > 0 {
			parts = append(parts, fmt.Sprintf("%s=%d", typ, n))
		}
	}
	return strings.Join(parts, ",")
}

func ParseCandidates(sdp string) []model.PeerCandidate {
	var out []model.PeerCandidate
	seen := map[string]bool{}
	for _, rawLine := range strings.Split(sdp, "\n") {
		line := strings.TrimSpace(rawLine)
		line = strings.TrimPrefix(line, "a=")
		if !strings.HasPrefix(line, "candidate:") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 8 || fields[6] != "typ" {
			continue
		}
		addr := fields[4]
		port := fields[5]
		proto := fields[2]
		typ := fields[7]
		ip := net.ParseIP(addr)
		if ip == nil {
			continue
		}
		private := ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsUnspecified()
		if typ == "host" && private {
			continue
		}
		if typ != "srflx" && typ != "relay" && typ != "host" {
			continue
		}
		family := "ipv6"
		if ip.To4() != nil {
			family = "ipv4"
		}
		key := addr + "|" + port + "|" + proto + "|" + family
		if seen[key] {
			continue
		}
		seen[key] = true
		source := "stun"
		switch typ {
		case "relay":
			source = "turn"
		case "host":
			source = "host"
		}
		out = append(out, model.PeerCandidate{
			Address:  net.JoinHostPort(addr, port),
			Family:   family,
			Protocol: proto,
			Source:   source,
		})
	}
	return out
}
