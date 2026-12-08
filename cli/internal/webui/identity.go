package webui

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// nonceHeader carries the one-time value a stop request answers. The gateway
// hands it out with a proof, and only when it accepts stop requests.
const nonceHeader = "X-Albedo-Gateway-Nonce"

// stopHeader carries a stop request's proof (stopProof).
const stopHeader = "X-Albedo-Gateway-Stop"

// nonceLifetime is how long a handed-out nonce can stop the gateway.
const nonceLifetime = time.Minute

// maxRedeemed bounds the redeemed nonces a gateway remembers to refuse their
// replay. Only a caller with the secret redeems one, and the first stops the
// gateway, so the bound is never reached in use; past it, a stop request is
// refused rather than a remembered nonce forgotten.
const maxRedeemed = 64

// now is the gateway's clock. Tests replace it.
var now = time.Now

// Identity answers IdentityPath for one gateway process: the proof that it
// owns web.json, and a stop request from a caller that holds the same secret.
// A stop request is how a command stops the gateway where it cannot hold the
// process by a handle that a reused PID cannot redirect (RequestStop).
type Identity struct {
	// Stop shuts the gateway down as SIGTERM would. Nil refuses stop
	// requests.
	Stop func()
	// redeemed holds each nonce used for a stop request until it expires.
	// A nonce carries its own issue time and proof, so handing one out
	// stores nothing and cannot evict another caller's.
	redeemed map[string]time.Time
	Secret   string
	PID      int

	mu      sync.Mutex
	stopped bool
}

// ServeHTTP answers a proof (GET with a challenge) and a stop request (POST
// with a nonce and its proof). Only a process that read the manifest can
// answer or send either, and both name the gateway's own process.
func (id *Identity) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if id == nil || id.Secret == "" {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	switch r.Method {
	case http.MethodGet:
		challenge := r.Header.Get(identityHeader)
		if challenge == "" {
			http.NotFound(w, r)
			return
		}
		if id.Stop != nil {
			w.Header().Set(nonceHeader, id.issue())
		}
		w.Header().Set("Content-Type", "text/plain")
		_, _ = io.WriteString(w, gatewayProof(id.Secret, challenge, id.PID))
	case http.MethodPost:
		nonce := r.Header.Get(nonceHeader)
		proof := r.Header.Get(stopHeader)
		if id.Stop == nil || nonce == "" || !hmac.Equal([]byte(proof), []byte(stopProof(id.Secret, nonce, id.PID))) || !id.redeem(nonce) {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		// The gateway closes every connection as it stops, so the answer
		// must reach the connection before the stop begins.
		w.Header().Set("Content-Length", "0")
		w.WriteHeader(http.StatusAccepted)
		_ = http.NewResponseController(w).Flush()
		id.mu.Lock()
		first := !id.stopped
		id.stopped = true
		id.mu.Unlock()
		if first {
			go id.Stop()
		}
	default:
		http.NotFound(w, r)
	}
}

// issue hands out a nonce: its issue time and random text, authenticated with
// the secret for this process.
func (id *Identity) issue() string {
	body := strconv.FormatInt(now().Unix(), 10) + "." + rand.Text()
	return body + "." + id.nonceMAC(body)
}

func (id *Identity) nonceMAC(body string) string {
	mac := hmac.New(sha256.New, []byte(id.Secret))
	mac.Write([]byte("nonce\x00" + body + "\x00" + strconv.Itoa(id.PID)))
	return hex.EncodeToString(mac.Sum(nil))
}

// redeem uses up nonce, and reports whether this gateway issued it, it is
// still fresh, and it was not used before.
func (id *Identity) redeem(nonce string) bool {
	body, mac, ok := strings.CutLast(nonce, ".")
	if !ok || !hmac.Equal([]byte(mac), []byte(id.nonceMAC(body))) {
		return false
	}
	stamp, _, _ := strings.Cut(body, ".")
	seconds, err := strconv.ParseInt(stamp, 10, 64)
	issued, current := time.Unix(seconds, 0), now()
	if err != nil || issued.After(current) || current.Sub(issued) > nonceLifetime {
		return false
	}
	id.mu.Lock()
	defer id.mu.Unlock()
	for value, at := range id.redeemed {
		if current.Sub(at) > nonceLifetime {
			delete(id.redeemed, value)
		}
	}
	if _, used := id.redeemed[nonce]; used || len(id.redeemed) >= maxRedeemed {
		return false
	}
	if id.redeemed == nil {
		id.redeemed = map[string]time.Time{}
	}
	id.redeemed[nonce] = issued
	return true
}

// stopProof binds a stop request to the secret, the nonce the gateway handed
// out, and the process it stops.
func stopProof(secret, nonce string, pid int) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte("stop\x00" + nonce + "\x00" + strconv.Itoa(pid)))
	return hex.EncodeToString(mac.Sum(nil))
}

// ErrUnproven is a listener that did not prove it is the gateway recorded in
// the manifest, or a proven gateway that handed out no nonce because it
// accepts no stop request. Nothing was asked of it.
var ErrUnproven = errors.New("the listener did not prove it is the recorded gateway")

// ErrStopUnanswered is a stop request that may have reached the gateway but
// got no answer. The gateway may be stopping, so the caller checks whether its
// process exits.
var ErrStopUnanswered = errors.New("the gateway did not answer the stop request")

// RequestStop asks the gateway recorded in manifest to shut down. It first
// checks the gateway's proof, so a listener that took the recorded port is
// asked nothing. The gateway accepts the request and then stops; the caller
// waits for the process to exit. Only the recorded URL's scheme and host
// count: the CLI records bare origins, and a record with a path, query, or
// fragment is challenged and stopped at the origin's identity route, as
// ProveGateway proves it. The proof, not the address, says which gateway
// answers.
func RequestStop(manifest Manifest) error {
	return RequestStopContext(context.Background(), manifest)
}

// RequestStopContext asks the gateway recorded in manifest to shut down,
// honoring ctx for the challenge and stop requests.
func RequestStopContext(ctx context.Context, manifest Manifest) error {
	origin, err := url.Parse(manifest.URL)
	if err != nil {
		return ErrUnproven
	}
	target, nonce, proven := challengeGateway(ctx, manifest, origin)
	if !proven || nonce == "" {
		return ErrUnproven
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, target.String(), http.NoBody)
	if err != nil {
		return fmt.Errorf("%w: %w", ErrStopUnanswered, err)
	}
	request.Header.Set(nonceHeader, nonce)
	request.Header.Set(stopHeader, stopProof(manifest.Secret, nonce, manifest.PID))
	response, err := identityClient.Do(request)
	if err != nil {
		// The gateway may have accepted the request and closed the
		// connection before its answer arrived. The client cannot tell that
		// from a request that never reached it.
		return fmt.Errorf("%w: %w", ErrStopUnanswered, err)
	}
	_ = response.Body.Close()
	if response.StatusCode != http.StatusAccepted {
		return fmt.Errorf("the gateway refused the stop request (status %d)", response.StatusCode)
	}
	return nil
}

// challengeGateway sends a fresh challenge to IdentityPath at origin and
// reports whether the answer proves the gateway that wrote manifest. It also
// returns the identity URL it used and the nonce the gateway handed out with
// its proof, empty when the gateway accepts no stop request. A wrong backend,
// a timeout, or a redirect proves nothing.
func challengeGateway(ctx context.Context, manifest Manifest, origin *url.URL) (*url.URL, string, bool) {
	if manifest.Secret == "" || manifest.PID <= 0 || origin == nil || origin.Host == "" {
		return nil, "", false
	}
	target := *origin
	target.Path, target.RawPath, target.RawQuery, target.Fragment = IdentityPath, "", "", ""
	challenge := rand.Text()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, target.String(), http.NoBody)
	if err != nil {
		return nil, "", false
	}
	request.Header.Set(identityHeader, challenge)
	response, err := identityClient.Do(request)
	if err != nil {
		return nil, "", false
	}
	defer func() { _ = response.Body.Close() }()
	answer, err := io.ReadAll(io.LimitReader(response.Body, 256))
	if err != nil || response.StatusCode != http.StatusOK || !hmac.Equal(answer, []byte(gatewayProof(manifest.Secret, challenge, manifest.PID))) {
		return nil, "", false
	}
	return &target, response.Header.Get(nonceHeader), true
}
