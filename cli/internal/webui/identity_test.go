package webui

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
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
	forged, _ := http.NewRequest(http.MethodPost, listener.URL+IdentityPath, nil)
	forged.Header.Set(nonceHeader, "made-up")
	forged.Header.Set(stopHeader, stopProof(identity.Secret, "made-up", os.Getpid()))
	if response, err := http.DefaultClient.Do(forged); err != nil || response.StatusCode != http.StatusForbidden {
		t.Fatalf("an unissued nonce returned %v, %v", response, err)
	}
	if stops.Load() != 0 {
		t.Fatal("the gateway stopped for a caller without its secret")
	}

	if err := RequestStop(manifest); err != nil {
		t.Fatal(err)
	}
	// The gateway stops in the background; wait for it.
	select {
	case <-stopped:
	case <-time.After(10 * time.Second):
		t.Fatal("the gateway did not stop")
	}

	// A replayed request is refused: its nonce is used up.
	challenge, _ := http.NewRequest(http.MethodGet, listener.URL+IdentityPath, nil)
	challenge.Header.Set(identityHeader, "c")
	response, err := http.DefaultClient.Do(challenge)
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	nonce := response.Header.Get(nonceHeader)
	replay := func() int {
		request, _ := http.NewRequest(http.MethodPost, listener.URL+IdentityPath, nil)
		request.Header.Set(nonceHeader, nonce)
		request.Header.Set(stopHeader, stopProof(identity.Secret, nonce, os.Getpid()))
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		return response.StatusCode
	}
	if first, second := replay(), replay(); first != http.StatusAccepted || second != http.StatusForbidden {
		t.Fatalf("a nonce answered %d then %d, want 202 then 403", first, second)
	}
	if stops.Load() != 1 {
		t.Fatalf("the gateway stopped %d times, want once", stops.Load())
	}

	// A gateway that accepts no stop request is reported, not asked.
	quiet := httptest.NewServer(&Identity{Secret: identity.Secret, PID: os.Getpid()})
	t.Cleanup(quiet.Close)
	if err := RequestStop(Manifest{URL: quiet.URL, PID: os.Getpid(), Secret: identity.Secret}); !errors.Is(err, ErrStopUnsupported) {
		t.Fatalf("a gateway without stop requests returned %v", err)
	}
}
