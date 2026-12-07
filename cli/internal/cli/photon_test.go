package cli

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"albedo/cli/internal/daemon"
)

type stalledPhotonStatus struct{ attempts int }

func (s *stalledPhotonStatus) RoundTrip(req *http.Request) (*http.Response, error) {
	s.attempts++
	<-req.Context().Done()
	return nil, req.Context().Err()
}

func TestPhotonSetupDeadlineDuringStatusRead(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 12345}, nil)
		transport := &stalledPhotonStatus{}
		conn.HTTPClient().Transport = transport
		start := time.Now()
		err := waitForPhoton(context.Background(), conn, photonPairing{Session: "paired"})
		if err == nil || !strings.Contains(err.Error(), "albedo photon status") {
			t.Fatalf("expected instructions for checking the saved pairing, got %v", err)
		}
		if transport.attempts < 2 || time.Since(start) != 30*time.Second {
			t.Fatalf("readiness wait ended after %d attempts in %s", transport.attempts, time.Since(start))
		}
	})
}

func TestPhotonCredentialsStayOnOriginalHost(t *testing.T) {
	var leaked bool
	other := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { leaked = true }))
	defer other.Close()
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL, http.StatusTemporaryRedirect)
	}))
	defer origin.Close()
	_, err := photonJSON(t.Context(), origin.URL, "/projects/one/users/", "Basic private", nil)
	if err == nil || leaked {
		t.Fatalf("redirect returned %v, followed: %t", err, leaked)
	}
}
