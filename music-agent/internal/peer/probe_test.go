package peer

import "testing"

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
