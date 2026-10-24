package webui

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"time"
)

// TailscaleNetwork is the range Tailscale hands its devices addresses from.
// Its traffic is authenticated and encrypted device to device, which is why
// `albedo web` shares to it without being asked.
var TailscaleNetwork = &net.IPNet{IP: net.IPv4(100, 64, 0, 0).To4(), Mask: net.CIDRMask(10, 32)}

// Tailnet is this machine on a Tailscale network: the names other devices
// reach it by (MagicDNS, whose suffix is the tailnet's own), and the
// certificate domains the control server reports.
type Tailnet struct {
	Names       []string
	certDomains []string
}

// CanServeHTTPS reports whether the control server offers a certificate for
// this machine's MagicDNS name. A wildcard certificate covers one label.
func (t Tailnet) CanServeHTTPS() bool {
	if len(t.Names) == 0 {
		return false
	}
	name := t.Names[0]
	for _, domain := range t.certDomains {
		if certificateCovers(domain, name) {
			return true
		}
	}
	return false
}

// certificateCovers reports whether a certificate domain covers name. A
// wildcard covers exactly one label.
func certificateCovers(domain, name string) bool {
	domain = strings.TrimSuffix(strings.ToLower(domain), ".")
	name = strings.ToLower(name)
	if domain == name {
		return true
	}
	suffix, wildcard := strings.CutPrefix(domain, "*.")
	if !wildcard {
		return false
	}
	label, rest, found := strings.Cut(name, ".")
	return found && label != "" && rest == suffix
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

// Serve is this listener's claim on the node's https:443 root, which
// `tailscale serve` publishes. Claim points the root here and returns the
// origin it serves; Release removes it only while it still proxies this
// listener.
type Serve struct {
	target string
	run    func(context.Context, ...string) (string, error)
}

// NewServe is the claim for the listener on port.
func NewServe(port int) Serve {
	return newServe(port, runTailscale)
}

// newServe is NewServe with the CLI effect supplied, for tests.
func newServe(port int, run func(context.Context, ...string) (string, error)) Serve {
	return Serve{target: loopbackTarget(port), run: run}
}

// Claim points the https:443 root at this listener, reuses a root that already
// points here, and returns an error for one that publishes something else. It
// returns the origin the root serves.
func (s Serve) Claim(ctx context.Context) (*url.URL, error) {
	state, err := s.state(ctx)
	if err != nil {
		return nil, fmt.Errorf("cannot read the tailscale serve config: %w", err)
	}
	switch state := state.(type) {
	case rootOurs:
		return httpsOrigin(state.hostport)
	case rootBusy:
		return nil, fmt.Errorf("tailscale serve already publishes %s; run `tailscale serve status` to see it, or pass --public-url with the address it serves", strings.Join(state.published, ", "))
	case rootFree:
		output, err := s.run(ctx, "serve", "--bg", "--https="+tailnetServePort, s.target)
		if err != nil {
			return nil, s.removeUnconfirmed(ctx, fmt.Errorf("cannot serve https on the tailnet: %w", err))
		}
		// tailscale serve exits 0 after printing how to enable HTTPS
		// certificates when the tailnet has not, so read the config back
		// instead of trusting the exit status.
		next, err := s.state(ctx)
		if err != nil {
			return nil, s.removeUnconfirmed(ctx, didNotKeep(output, err))
		}
		ours, ok := next.(rootOurs)
		if !ok {
			return nil, didNotKeep(output, nil)
		}
		origin, err := httpsOrigin(ours.hostport)
		if err != nil {
			return nil, s.removeUnconfirmed(ctx, err)
		}
		return origin, nil
	}
	return nil, fmt.Errorf("classifyRoot returned a state Claim does not handle")
}

// removeUnconfirmed removes a handler Claim may have created when it cannot
// return it, ignoring cancellation.
func (s Serve) removeUnconfirmed(ctx context.Context, cause error) error {
	if err := s.Release(context.WithoutCancel(ctx)); err != nil {
		return fmt.Errorf("%w (and could not remove the tailscale serve handler it may have created: %v)", cause, err)
	}
	return cause
}

// Release removes the https:443 root if it still proxies this listener. A root
// that now points somewhere else is left alone: someone replaced it, and it no
// longer belongs to this command.
func (s Serve) Release(ctx context.Context) error {
	state, err := s.state(ctx)
	if err != nil {
		return err
	}
	if _, ok := state.(rootOurs); !ok {
		return nil
	}
	_, err = s.run(ctx, "serve", "--https="+tailnetServePort, "--set-path", "/", "off")
	return err
}

func (s Serve) state(ctx context.Context) (rootState, error) {
	output, err := s.run(ctx, "serve", "status", "--json")
	if err != nil {
		return nil, err
	}
	return classifyRoot([]byte(output), s.target)
}

func didNotKeep(output string, err error) error {
	if detail := strings.TrimSpace(output); detail != "" {
		return fmt.Errorf("tailscale serve did not keep the https handler: %s", detail)
	}
	if err != nil {
		return fmt.Errorf("tailscale serve did not keep the https handler: %w", err)
	}
	return fmt.Errorf("tailscale serve did not keep the https handler; check `tailscale serve status`")
}

// rootState is what the node's https:443 root is.
type rootState interface{ rootState() }

// rootFree is a root nothing publishes.
type rootFree struct{}

// rootOurs is a root that proxies this listener at hostport.
type rootOurs struct{ hostport string }

// rootBusy is a root someone else publishes. Published names the entries that
// keep it from being free, as the config names them (a web host, tcp:port, a
// service, funnel:host, foreground:session, or an unknown key); Claim turns
// them into the refusal.
type rootBusy struct{ published []string }

func (rootFree) rootState() {}
func (rootOurs) rootState() {}
func (rootBusy) rootState() {}

// classifyRoot reports what the `tailscale serve status --json` document says
// the node's https:443 root is. An unknown key fails closed before a matching
// web root is reused: a newer tailscale could publish through it, and creating
// or reusing ours might replace it. Only after that does a matching root count
// as ours; any other published entry keeps the root busy.
func classifyRoot(status []byte, target string) (rootState, error) {
	var parsed struct {
		TCP map[string]json.RawMessage `json:"TCP"`
		Web map[string]struct {
			Handlers map[string]struct{ Proxy string } `json:"Handlers"`
		} `json:"Web"`
		Services    map[string]json.RawMessage `json:"Services"`
		AllowFunnel map[string]bool            `json:"AllowFunnel"`
		Foreground  map[string]json.RawMessage `json:"Foreground"`
	}
	if err := json.Unmarshal(status, &parsed); err != nil {
		return nil, fmt.Errorf("tailscale serve status: %w", err)
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(status, &fields); err != nil {
		return nil, fmt.Errorf("tailscale serve status: %w", err)
	}
	var unknown []string
	for key := range fields {
		switch key {
		case "TCP", "Web", "Services", "AllowFunnel", "Foreground":
		default:
			unknown = append(unknown, key)
		}
	}
	if len(unknown) > 0 {
		slices.Sort(unknown)
		return rootBusy{published: unknown}, nil
	}
	hostports := make([]string, 0, len(parsed.Web))
	for hostport := range parsed.Web {
		hostports = append(hostports, hostport)
	}
	slices.Sort(hostports)
	for _, hostport := range hostports {
		_, port, err := net.SplitHostPort(hostport)
		if err != nil || port != tailnetServePort {
			continue
		}
		if handler, ok := parsed.Web[hostport].Handlers["/"]; ok && handler.Proxy == target {
			return rootOurs{hostport: hostport}, nil
		}
	}
	var published []string
	for host := range parsed.Web {
		published = append(published, host)
	}
	for port := range parsed.TCP {
		published = append(published, "tcp:"+port)
	}
	for name := range parsed.Services {
		published = append(published, name)
	}
	for host := range parsed.AllowFunnel {
		published = append(published, "funnel:"+host)
	}
	for session := range parsed.Foreground {
		published = append(published, "foreground:"+session)
	}
	if len(published) == 0 {
		return rootFree{}, nil
	}
	slices.Sort(published)
	return rootBusy{published: published}, nil
}

// tailnetServePort is the https port `tailscale serve` terminates TLS on; the
// certificate and the handshake belong to tailscaled.
const tailnetServePort = "443"

// loopbackTarget is where tailscaled proxies the https root: this listener,
// as plain http on loopback.
func loopbackTarget(port int) string {
	return (&url.URL{Scheme: "http", Host: net.JoinHostPort("127.0.0.1", strconv.Itoa(port))}).String()
}

// httpsOrigin is the origin hostport serves over https, in the canonical form.
func httpsOrigin(hostport string) (*url.URL, error) {
	return ParseOrigin((&url.URL{Scheme: "https", Host: hostport}).String())
}

// runTailscale runs the tailscale CLI and keeps its own message, which names
// the fix (no tailnet, https not enabled, no permission) rather than only an
// exit status.
func runTailscale(ctx context.Context, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, "tailscale", args...)
	var stdout, stderr bytes.Buffer
	command.Stdout, command.Stderr = &stdout, &stderr
	err := command.Run()
	if err != nil {
		message := strings.TrimSpace(stderr.String())
		if message == "" {
			message = strings.TrimSpace(stdout.String())
		}
		if message != "" {
			err = fmt.Errorf("%w: %s", err, message)
		}
	}
	return stdout.String(), err
}

func parseTailnet(status []byte) (Tailnet, bool) {
	var parsed struct {
		BackendState string
		Self         struct{ DNSName string }
		CertDomains  []string
	}
	if err := json.Unmarshal(status, &parsed); err != nil || parsed.BackendState != "Running" {
		return Tailnet{}, false
	}
	full := strings.ToLower(strings.TrimSuffix(parsed.Self.DNSName, "."))
	if full == "" {
		return Tailnet{}, false
	}
	short, _, _ := strings.Cut(full, ".")
	return Tailnet{Names: []string{full, short}, certDomains: parsed.CertDomains}, true
}
