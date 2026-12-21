package peer

import (
	"context"
	"testing"
	"time"

	"music-agent/internal/model"
)

func TestDirectICEServersStripsTURN(t *testing.T) {
	in := []model.ICEServer{
		{URLs: []string{"stun:1.2.3.4:3478"}},
		{
			URLs: []string{
				"turn:1.2.3.4:3478?transport=udp",
				"TURNS:1.2.3.4:5349?transport=tcp",
				"turn:1.2.3.4:3478?transport=tcp",
			},
			Username:   "u",
			Credential: "p",
		},
		{
			URLs:     []string{"stun:5.6.7.8:3478", "turn:5.6.7.8:3478"},
			Username: "u2",
		},
	}
	out := directICEServers(in)
	if len(out) != 2 {
		t.Fatalf("len = %d, want 2: %+v", len(out), out)
	}
	if len(out[0].URLs) != 1 || out[0].URLs[0] != "stun:1.2.3.4:3478" {
		t.Fatalf("out[0] = %+v", out[0])
	}
	if len(out[1].URLs) != 1 || out[1].URLs[0] != "stun:5.6.7.8:3478" {
		t.Fatalf("out[1] = %+v", out[1])
	}
	// Credentials must not leak into entries that originally had TURN URLs.
	if out[1].Username != "" || out[1].Credential != "" {
		t.Fatalf("out[1] credentials = %q/%q, want empty", out[1].Username, out[1].Credential)
	}

	urls := stunURLs(in)
	if len(urls) != 2 || urls[0] != "stun:1.2.3.4:3478" || urls[1] != "stun:5.6.7.8:3478" {
		t.Fatalf("stunURLs = %+v", urls)
	}
}

func TestParseSrflxPorts(t *testing.T) {
	sdp := "v=0\n" +
		"a=candidate:1 1 udp 2122260223 192.168.1.2 50000 typ host\n" +
		"a=candidate:2 1 udp 1686052607 203.0.113.5 61001 typ srflx raddr 192.168.1.2 rport 50000\n" +
		"a=candidate:3 1 udp 1686052607 203.0.113.5 61001 typ srflx raddr 192.168.1.2 rport 50000\n" +
		"a=candidate:4 1 udp 41885439 198.51.100.7 3478 typ relay raddr 203.0.113.5 rport 61001\n"
	ports := parseSrflxPorts(sdp)
	if len(ports) != 1 {
		t.Fatalf("ports = %+v, want one unique srflx port", ports)
	}
	if _, ok := ports["61001"]; !ok {
		t.Fatalf("ports = %+v, want 61001", ports)
	}

	symmetric := "a=candidate:2 1 udp 1686052607 203.0.113.5 61001 typ srflx\n" +
		"a=candidate:3 1 udp 1686052607 203.0.113.5 61002 typ srflx\n"
	if got := parseSrflxPorts(symmetric); len(got) != 2 {
		t.Fatalf("symmetric ports = %+v, want 2", got)
	}
	if got := parseSrflxPorts("a=candidate:1 1 udp 1 192.168.1.2 5000 typ host\n"); len(got) != 0 {
		t.Fatalf("host-only ports = %+v, want empty", got)
	}
}

func TestCandidateTypeSummary(t *testing.T) {
	sdp := "a=candidate:1 1 udp 1 192.168.1.2 5000 typ host\n" +
		"a=candidate:2 1 udp 1 192.168.1.3 5001 typ host\n" +
		"a=candidate:3 1 udp 1 203.0.113.5 61001 typ srflx\n" +
		"a=candidate:4 1 udp 1 198.51.100.7 3478 typ relay\n"
	if got := candidateTypeSummary(sdp); got != "host=2,srflx=1,relay=1" {
		t.Fatalf("summary = %q", got)
	}
	if got := candidateTypeSummary("v=0\n"); got != "none" {
		t.Fatalf("empty summary = %q", got)
	}
}

func TestProbeNATNoServers(t *testing.T) {
	if got := ProbeNAT(context.Background(), nil, time.Second); got != "unknown" {
		t.Fatalf("ProbeNAT(nil) = %q, want unknown", got)
	}
}

func TestShouldUseICEInterface(t *testing.T) {
	virtual := []string{
		"docker0", "docker_gwbridge", "br-1a2b3c4d5e6f", "veth123456",
		"virbr0", "podman0", "lxcbr0", "lxdbr0", "incusbr0", "cni0",
		"cali1234", "cilium_net", "flannel.1", "vxlan.calico", "kube-ipvs0",
		"vmnet1", "vboxnet0", "Docker0",
	}
	for _, name := range virtual {
		if shouldUseICEInterface(name) {
			t.Errorf("shouldUseICEInterface(%q) = true, want false", name)
		}
	}

	physical := []string{"enp4s0", "eth0", "wlan0", "ens33", "eno1", "en0", "lo"}
	for _, name := range physical {
		if !shouldUseICEInterface(name) {
			t.Errorf("shouldUseICEInterface(%q) = false, want true", name)
		}
	}
}
