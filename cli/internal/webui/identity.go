package webui

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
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

// maxNonces bounds the nonces a gateway remembers. A new one past the bound
// drops the oldest.
const maxNonces = 16

// Identity answers IdentityPath for one gateway process: the proof that it
// owns web.json, and a stop request from a caller that holds the same secret.
// A stop request is how a command stops the gateway where it cannot hold the
// process by a handle that a reused PID cannot redirect (RequestStop).
type Identity struct {
	// Stop shuts the gateway down as SIGTERM would. Nil refuses stop
	// requests.
	Stop   func()
	nonces map[string]time.Time
	Secret string
	PID    int

	mu      sync.Mutex
	stopped bool
}

// AnswerIdentity answers a challenge sent to IdentityPath for the gateway
// with secret running as pid. It accepts no stop request.
func AnswerIdentity(w http.ResponseWriter, r *http.Request, secret string, pid int) {
	(&Identity{Secret: secret, PID: pid}).ServeHTTP(w, r)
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

func (id *Identity) issue() string {
	nonce := rand.Text()
	now := time.Now()
	id.mu.Lock()
	defer id.mu.Unlock()
	if id.nonces == nil {
		id.nonces = map[string]time.Time{}
	}
	for value, issued := range id.nonces {
		if now.Sub(issued) > nonceLifetime {
			delete(id.nonces, value)
		}
	}
	if len(id.nonces) >= maxNonces {
		oldest, at := "", now
		for value, issued := range id.nonces {
			if !issued.After(at) {
				oldest, at = value, issued
			}
		}
		delete(id.nonces, oldest)
	}
	id.nonces[nonce] = now
	return nonce
}

// redeem uses up nonce, and reports whether it was handed out and is still
// fresh.
func (id *Identity) redeem(nonce string) bool {
	id.mu.Lock()
	defer id.mu.Unlock()
	issued, ok := id.nonces[nonce]
	delete(id.nonces, nonce)
	return ok && time.Since(issued) <= nonceLifetime
}

// stopProof binds a stop request to the secret, the nonce the gateway handed
// out, and the process it stops.
func stopProof(secret, nonce string, pid int) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte("stop\x00" + nonce + "\x00" + strconv.Itoa(pid)))
	return hex.EncodeToString(mac.Sum(nil))
}

// ErrUnproven is a listener that did not prove it is the gateway recorded in
// the manifest. Nothing was asked of it.
var ErrUnproven = errors.New("the listener did not prove it is the recorded gateway")

// ErrStopUnsupported is a proven gateway that accepts no stop request: one
// from a release before stop requests.
var ErrStopUnsupported = errors.New("the gateway does not accept stop requests")

// ErrStopUnanswered is a stop request that may have reached the gateway but
// got no answer. The gateway may be stopping, so the caller checks whether its
// process exits.
var ErrStopUnanswered = errors.New("the gateway did not answer the stop request")

// RequestStop asks the gateway recorded in manifest to shut down. It first
// checks the gateway's proof, so a listener that took the recorded port is
// asked nothing. The gateway accepts the request and then stops; the caller
// waits for the process to exit.
func RequestStop(manifest Manifest) error {
	if manifest.Secret == "" || manifest.URL == "" || manifest.PID <= 0 {
		return ErrUnproven
	}
	target := strings.TrimSuffix(manifest.URL, "/") + IdentityPath
	challenge := rand.Text()
	request, err := http.NewRequest(http.MethodGet, target, nil)
	if err != nil {
		return err
	}
	request.Header.Set(identityHeader, challenge)
	response, err := identityClient.Do(request)
	if err != nil {
		return fmt.Errorf("%w: %w", ErrUnproven, err)
	}
	answer, err := io.ReadAll(io.LimitReader(response.Body, 256))
	response.Body.Close()
	if err != nil || response.StatusCode != http.StatusOK || !hmac.Equal(answer, []byte(gatewayProof(manifest.Secret, challenge, manifest.PID))) {
		return ErrUnproven
	}
	nonce := response.Header.Get(nonceHeader)
	if nonce == "" {
		return ErrStopUnsupported
	}
	request, err = http.NewRequest(http.MethodPost, target, nil)
	if err != nil {
		return err
	}
	request.Header.Set(nonceHeader, nonce)
	request.Header.Set(stopHeader, stopProof(manifest.Secret, nonce, manifest.PID))
	response, err = identityClient.Do(request)
	if err != nil {
		// The gateway may have accepted the request and closed the
		// connection before its answer arrived. The client cannot tell that
		// from a request that never reached it.
		return fmt.Errorf("%w: %w", ErrStopUnanswered, err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusAccepted {
		return fmt.Errorf("the gateway refused the stop request (status %d)", response.StatusCode)
	}
	return nil
}
