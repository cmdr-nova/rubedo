package webui

import (
	"context"
	"encoding/json"
	"net"
	"os/exec"
	"strings"
	"time"
)

// TailscaleNetwork is the range Tailscale hands its devices addresses from.
// Its traffic is authenticated and encrypted device to device, which is why
// `albedo web` shares to it without being asked.
var TailscaleNetwork = &net.IPNet{IP: net.IPv4(100, 64, 0, 0).To4(), Mask: net.CIDRMask(10, 32)}

// Tailnet is this machine on a Tailscale network: the names other devices
// reach it by (MagicDNS, whose suffix is the tailnet's own).
type Tailnet struct {
	Names []string
}

// CurrentTailnet asks the tailscale CLI who this machine is, and reports
// false when it is not installed, not running or not signed in.
func CurrentTailnet(ctx context.Context) (Tailnet, bool) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "tailscale", "status", "--json", "--peers=false").Output()
	if err != nil {
		return Tailnet{}, false
	}
	return parseTailnet(out)
}

func parseTailnet(status []byte) (Tailnet, bool) {
	var parsed struct {
		BackendState string
		Self         struct{ DNSName string }
	}
	if err := json.Unmarshal(status, &parsed); err != nil || parsed.BackendState != "Running" {
		return Tailnet{}, false
	}
	full := strings.ToLower(strings.TrimSuffix(parsed.Self.DNSName, "."))
	if full == "" {
		return Tailnet{}, false
	}
	short, _, _ := strings.Cut(full, ".")
	return Tailnet{Names: []string{full, short}}, true
}
