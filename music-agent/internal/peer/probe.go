package peer

import (
	"context"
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
