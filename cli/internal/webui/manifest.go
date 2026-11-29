package webui

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"albedo/cli/internal/config"
)

// Options is what a web listener serves and how it is published: the flags a
// running server must match, and what --new-link resumes. A field here is a
// flag in newWeb, a line in serveArgs, and a condition in backgroundWeb's
// changed-options check.
type Options struct {
	// NoAuthOverride selects keyless or authenticated mode. Nil follows exposure.
	NoAuthOverride *bool `json:"no_auth_override,omitempty"`
	// BindURL records the explicit listener URL, including its requested port.
	BindURL string `json:"bind_url,omitempty"`
	// Public is the origin a proxy serves this listener through, in the form
	// ParseOrigin returns, and empty when it is not behind a proxy.
	Public string   `json:"public,omitempty"`
	Allow  []string `json:"allow,omitempty"`
	// Port is the command's requested port or, in a manifest, the bound port.
	Port         int  `json:"port"`
	Local        bool `json:"local,omitempty"`
	TailnetHTTPS bool `json:"tailnet_https,omitempty"`
}

// PublicOrigin is the origin a proxy serves this listener through, and nil when
// it is not behind a proxy. A recorded origin that no longer parses counts as
// none: the links then stay on loopback.
func (o Options) PublicOrigin() *url.URL {
	origin, err := ParseOrigin(o.Public)
	if err != nil {
		return nil
	}
	return origin
}

// SameAllow reports whether other allows the same networks. The flags are a
// set: order, CIDR or address spelling, and a repeated network do not make a
// different server.
func (o Options) SameAllow(other Options) bool {
	return slices.Equal(canonicalNetworks(o.Allow), canonicalNetworks(other.Allow))
}

func canonicalNetworks(networks []string) []string {
	out := make([]string, len(networks))
	for i, text := range networks {
		network, err := ParseNetwork(text)
		if err != nil {
			out[i] = text
			continue
		}
		out[i] = network.String()
	}
	slices.Sort(out)
	return slices.Compact(out)
}

// Manifest describes a running albedo web listener: what it serves, and the
// process and addresses a later command needs to find it.
type Manifest struct {
	Names     []string `json:"names,omitempty"`
	Addresses []string `json:"addresses,omitempty"`
	URL       string   `json:"url"`
	Options
	PID    int  `json:"pid"`
	NoAuth bool `json:"no_auth,omitempty"`
	// Build identifies the gateway's executable (ExecutableBuild). Gateways
	// from before this field record none.
	Build string `json:"build,omitempty"`
	// Listen is the host the gateway's socket bound: 127.0.0.1, 0.0.0.0 or one
	// address. Addresses and Names say what it shared. Gateways from before
	// this field record none.
	Listen string `json:"listen,omitempty"`
	// Secret lets a later command prove that the listener at URL is this
	// gateway (ProveGateway). Gateways from before this field record none.
	Secret string `json:"secret,omitempty"`
	// Mode is how the gateway was launched: LaunchDetached, LaunchService or
	// LaunchForeground. Gateways from before this field record none.
	Mode string `json:"mode,omitempty"`
	// WebDist is the web files directory the gateway serves. A replacement
	// uses it when the replacing shell sets no ALBEDO_WEB_DIST.
	WebDist string `json:"web_dist,omitempty"`
	// Restore marks the record of a gateway that a failed replacement
	// stopped. It no longer runs, and the next albedo web starts it again
	// with these options.
	Restore bool `json:"restore,omitempty"`
	// FailedUpgrade is the build a restart was meant to bring up but did not.
	// A later command does not retry the same restart.
	FailedUpgrade string `json:"failed_upgrade,omitempty"`
}

// How a gateway was launched (Manifest.Mode).
const (
	LaunchDetached   = "detached"
	LaunchService    = "service"
	LaunchForeground = "foreground"
)

// ServedBeyondLoopback reports whether the recorded gateway listened beyond
// loopback or was published. A record from before Listen counts as loopback
// only, since nothing proves otherwise.
func (m Manifest) ServedBeyondLoopback() bool {
	if m.Listen == "" {
		return false
	}
	return !net.ParseIP(m.Listen).IsLoopback() || len(m.Addresses) > 0 || m.Public != "" || m.TailnetHTTPS
}

// RunsOtherBuild reports whether the recorded gateway runs code other than
// build. A gateway that recorded no build predates the field and so counts as
// other code. An unknown build proves nothing.
func (m Manifest) RunsOtherBuild(build string) bool {
	return build != "" && m.Build != build
}

// ExecutableBuild identifies an executable by the SHA-256 of its bytes. It is
// empty when the file cannot be read.
func ExecutableBuild(path string) string {
	file, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer file.Close()
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		return ""
	}
	return hex.EncodeToString(hash.Sum(nil))
}

// RunningBuild is the ExecutableBuild of this process. On Linux it reads the
// image the process runs, even after an upgrade replaced the file on disk.
var RunningBuild = sync.OnceValue(func() string {
	if build := ExecutableBuild("/proc/self/exe"); build != "" {
		return build
	}
	path, err := os.Executable()
	if err != nil {
		return ""
	}
	return ExecutableBuild(path)
})

// ManifestPath returns the shared web listener manifest path.
func ManifestPath() string { return filepath.Join(config.HomeDir(), "web.json") }

// ReadManifest reads and decodes a web listener manifest.
func ReadManifest(path string) (Manifest, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return Manifest{}, err
	}
	var manifest Manifest
	if err := json.Unmarshal(data, &manifest); err != nil {
		return Manifest{}, err
	}
	return manifest, nil
}

// WriteManifest atomically replaces path with a private web listener manifest.
func WriteManifest(path string, manifest Manifest) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	data, err := json.Marshal(manifest)
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".web.json-")
	if err != nil {
		return err
	}
	name := tmp.Name()
	defer os.Remove(name)
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(name, path)
}

// ManifestAlive reports whether the recorded process exists and listens on its
// URL. A server that takes its connection but answers late is busy, not dead.
func ManifestAlive(manifest Manifest) bool {
	if manifest.PID <= 0 || manifest.URL == "" {
		return false
	}
	process, err := os.FindProcess(manifest.PID)
	if err != nil || process == nil || process.Signal(os.Signal(syscall.Signal(0))) != nil {
		return false
	}
	response, err := manifestClient.Get(manifest.URL)
	if err != nil {
		var netErr net.Error
		return errors.As(err, &netErr) && netErr.Timeout()
	}
	response.Body.Close()
	return true
}

// A manifest points directly at the listener, including for interface binds.
var manifestClient = &http.Client{
	Timeout:   250 * time.Millisecond,
	Transport: &http.Transport{DisableKeepAlives: true},
	CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	},
}

// IdentityPath is where a gateway proves that it owns its manifest.
const IdentityPath = "/.albedo/gateway"

// identityHeader carries the caller's challenge to IdentityPath.
const identityHeader = "X-Albedo-Gateway-Challenge"

// NewGatewaySecret returns a fresh Manifest.Secret.
func NewGatewaySecret() string {
	return rand.Text()
}

// gatewayProof binds a challenge to the secret and to the process answering.
func gatewayProof(secret, challenge string, pid int) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(challenge + "\x00" + strconv.Itoa(pid)))
	return hex.EncodeToString(mac.Sum(nil))
}

// AnswerIdentity answers a challenge sent to IdentityPath for the gateway
// with secret running as pid. Only a process that read the manifest can
// answer, and the answer names its own process.
func AnswerIdentity(w http.ResponseWriter, r *http.Request, secret string, pid int) {
	challenge := r.Header.Get(identityHeader)
	if secret == "" || challenge == "" || r.Method != http.MethodGet {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/plain")
	_, _ = io.WriteString(w, gatewayProof(secret, challenge, pid))
}

// ProveGateway reports whether the listener at the manifest's URL is the
// gateway that wrote it, running as the recorded process. A manifest without
// a secret proves nothing.
func ProveGateway(manifest Manifest) bool {
	if manifest.Secret == "" || manifest.URL == "" || manifest.PID <= 0 {
		return false
	}
	challenge := rand.Text()
	request, err := http.NewRequest(http.MethodGet, strings.TrimSuffix(manifest.URL, "/")+IdentityPath, nil)
	if err != nil {
		return false
	}
	request.Header.Set(identityHeader, challenge)
	response, err := identityClient.Do(request)
	if err != nil {
		return false
	}
	defer response.Body.Close()
	answer, err := io.ReadAll(io.LimitReader(response.Body, 256))
	if err != nil || response.StatusCode != http.StatusOK {
		return false
	}
	return hmac.Equal(answer, []byte(gatewayProof(manifest.Secret, challenge, manifest.PID)))
}

var identityClient = &http.Client{
	Timeout:   2 * time.Second,
	Transport: &http.Transport{DisableKeepAlives: true},
	CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	},
}
