package webui

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// Where the CLI cannot hold a gateway's process, it asks the gateway to stop
// itself. Only a caller with web.json's secret for that process may, each
// request answers a nonce the gateway handed out once, and a listener that
// cannot prove it is the gateway is asked nothing.
func TestOnlyTheManifestsHolderStopsTheGateway(t *testing.T) {
	var stops atomic.Int32
	stopped := make(chan struct{}, 2)
	identity := &Identity{Secret: NewGatewaySecret(), PID: os.Getpid(), Stop: func() { stops.Add(1); stopped <- struct{}{} }}
	listener := httptest.NewServer(identity)
	t.Cleanup(listener.Close)
	manifest := Manifest{URL: listener.URL, PID: os.Getpid(), Secret: identity.Secret}

	for name, other := range map[string]Manifest{
		"another secret":  {URL: listener.URL, PID: os.Getpid(), Secret: NewGatewaySecret()},
		"another process": {URL: listener.URL, PID: os.Getpid() + 1, Secret: identity.Secret},
	} {
		if err := RequestStop(other); !errors.Is(err, ErrUnproven) {
			t.Errorf("a manifest with %s returned %v", name, err)
		}
	}
	// A nonce the gateway never issued, and a proof under another secret.
	forged, _ := http.NewRequestWithContext(t.Context(), http.MethodPost, listener.URL+IdentityPath, http.NoBody)
	forged.Header.Set(nonceHeader, "made-up")
	forged.Header.Set(stopHeader, stopProof(identity.Secret, "made-up", os.Getpid()))
	forgedResp, err := http.DefaultClient.Do(forged)
	if err != nil {
		t.Fatalf("an unissued nonce returned %v", err)
	}
	_ = forgedResp.Body.Close()
	if forgedResp.StatusCode != http.StatusForbidden {
		t.Fatalf("an unissued nonce returned %v", forgedResp)
	}
	if stops.Load() != 0 {
		t.Fatal("the gateway stopped for a caller without its secret")
	}

	if err = RequestStop(manifest); err != nil {
		t.Fatal(err)
	}
	// The gateway stops in the background; wait for it.
	select {
	case <-stopped:
	case <-time.After(10 * time.Second):
		t.Fatal("the gateway did not stop")
	}

	// A replayed request is refused: its nonce is used up.
	challenge, _ := http.NewRequestWithContext(t.Context(), http.MethodGet, listener.URL+IdentityPath, http.NoBody)
	challenge.Header.Set(identityHeader, "c")
	response, err := http.DefaultClient.Do(challenge)
	if err != nil {
		t.Fatal(err)
	}
	_ = response.Body.Close()
	nonce := response.Header.Get(nonceHeader)
	replay := func() int {
		request, _ := http.NewRequestWithContext(t.Context(), http.MethodPost, listener.URL+IdentityPath, http.NoBody)
		request.Header.Set(nonceHeader, nonce)
		request.Header.Set(stopHeader, stopProof(identity.Secret, nonce, os.Getpid()))
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		_ = response.Body.Close()
		return response.StatusCode
	}
	if first, second := replay(), replay(); first != http.StatusAccepted || second != http.StatusForbidden {
		t.Fatalf("a nonce answered %d then %d, want 202 then 403", first, second)
	}
	if stops.Load() != 1 {
		t.Fatalf("the gateway stopped %d times, want once", stops.Load())
	}

	// A gateway that accepts no stop request is refused, not asked.
	quiet := httptest.NewServer(&Identity{Secret: identity.Secret, PID: os.Getpid()})
	t.Cleanup(quiet.Close)
	if err := RequestStop(Manifest{URL: quiet.URL, PID: os.Getpid(), Secret: identity.Secret}); !errors.Is(err, ErrUnproven) {
		t.Fatalf("a gateway without stop requests returned %v", err)
	}
}

// The identity route answers before any host or network check, so anyone who
// reaches the gateway can ask for nonces. Those requests must not push out
// the nonce the CLI is about to redeem, and a nonce stops the gateway only
// while it is fresh and only once.
func TestNoncesFromOtherClientsDoNotBlockAStop(t *testing.T) {
	stopped := make(chan struct{}, 4)
	identity := &Identity{Secret: NewGatewaySecret(), PID: os.Getpid(), Stop: func() { stopped <- struct{}{} }}
	listener := httptest.NewServer(identity)
	t.Cleanup(listener.Close)
	issue := func() string {
		request, _ := http.NewRequestWithContext(t.Context(), http.MethodGet, listener.URL+IdentityPath, http.NoBody)
		request.Header.Set(identityHeader, "c")
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		_ = response.Body.Close()
		return response.Header.Get(nonceHeader)
	}
	redeem := func(nonce string) int {
		request, _ := http.NewRequestWithContext(t.Context(), http.MethodPost, listener.URL+IdentityPath, http.NoBody)
		request.Header.Set(nonceHeader, nonce)
		request.Header.Set(stopHeader, stopProof(identity.Secret, nonce, os.Getpid()))
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		_ = response.Body.Close()
		return response.StatusCode
	}
	mine := issue()
	for range 1000 {
		issue()
	}
	if status := redeem(mine); status != http.StatusAccepted {
		t.Fatalf("the CLI's nonce answered %d after other clients asked for nonces", status)
	}

	// A nonce whose time or random text was changed fails its own proof.
	other := issue()
	stamp, rest, _ := strings.Cut(other, ".")
	if status := redeem(stamp + "0." + rest); status != http.StatusForbidden {
		t.Fatalf("an edited nonce answered %d", status)
	}

	// A nonce past its lifetime is refused.
	previous := now
	t.Cleanup(func() { now = previous })
	stale := issue()
	now = func() time.Time { return previous().Add(nonceLifetime + time.Minute) }
	if status := redeem(stale); status != http.StatusForbidden {
		t.Fatalf("a stale nonce answered %d", status)
	}
}

// The proof and the stop request share one challenge exchange. It sends the
// challenge to the origin's identity route whatever path the address carries,
// a redirect proves nothing, and a stop request that gets no answer is told
// apart from a gateway that never proved itself.
func TestTheStopRequestKeepsTheProofsBoundaries(t *testing.T) {
	identity := &Identity{Secret: NewGatewaySecret(), PID: os.Getpid(), Stop: func() {}}
	routes := http.NewServeMux()
	routes.Handle(IdentityPath, identity)
	gateway := httptest.NewServer(routes)
	t.Cleanup(gateway.Close)
	manifest := Manifest{URL: gateway.URL, PID: os.Getpid(), Secret: identity.Secret}

	origin, _ := url.Parse(gateway.URL + "/some/page?q=1#part")
	if !ProveAt(manifest, origin) {
		t.Error("an address with a path did not reach the identity route")
	}

	// A record with a path is stopped at the origin's identity route too, so
	// a gateway ProveGateway calls ours is never left running for its path.
	var posted []string
	stopped := &Identity{Secret: identity.Secret, PID: identity.PID, Stop: func() {}}
	stopping := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			posted = append(posted, r.URL.RequestURI())
		}
		if r.URL.Path != IdentityPath {
			http.NotFound(w, r)
			return
		}
		stopped.ServeHTTP(w, r)
	}))
	t.Cleanup(stopping.Close)
	err := RequestStop(Manifest{URL: stopping.URL + "/some/page?q=1#part", PID: manifest.PID, Secret: manifest.Secret})
	if err != nil || !slices.Equal(posted, []string{IdentityPath}) {
		t.Errorf("a record with a path returned %v after posting to %q", err, posted)
	}

	redirect := httptest.NewServer(http.RedirectHandler(gateway.URL+IdentityPath, http.StatusTemporaryRedirect))
	t.Cleanup(redirect.Close)
	moved := Manifest{URL: redirect.URL, PID: manifest.PID, Secret: manifest.Secret}
	if ProveGateway(moved) {
		t.Error("a redirect to the gateway proved it")
	}
	if err = RequestStop(moved); !errors.Is(err, ErrUnproven) {
		t.Errorf("a redirect to the gateway returned %v", err)
	}

	// This gateway proves itself and drops the stop request unanswered.
	dropping := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			connection, _, _ := http.NewResponseController(w).Hijack()
			_ = connection.Close()
			return
		}
		identity.ServeHTTP(w, r)
	}))
	t.Cleanup(dropping.Close)
	err = RequestStop(Manifest{URL: dropping.URL, PID: manifest.PID, Secret: manifest.Secret})
	if !errors.Is(err, ErrStopUnanswered) || errors.Is(err, ErrUnproven) {
		t.Errorf("an unanswered stop request returned %v", err)
	}
}
