//go:build unix

// CLI scenarios: the built binary, driven as a user would, against the suite's
// one real daemon. Each scenario registers its own provider route and works in
// its own workspace; assertions read what a user observes -- command output,
// the session listing, the transcript -- plus what the provider recorded.
package e2e

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
)

// A prompt sent with `albedo send` must come back as assistant text: the
// provider configuration reaches the daemon's upstream client, the turn runs,
// and the committed transcript records the reply. The provider's recorded
// request is the proof the daemon actually called the model. The CLI runs
// alone in its directory, as a client-only installation without the daemon's
// companion executables, which can still use a running daemon.
func TestSendTurnReachesProviderAndTranscript(t *testing.T) {
	profile := providerRoute(t, echoReply)
	t.Parallel()
	workspace := t.TempDir()
	id := newSession(t, workspace)

	prompt := "e2e turn through the cli"
	var sent daemon.SendResult
	client := filepath.Join(t.TempDir(), "albedo")
	if err := os.Link(suite.cli, client); err != nil {
		t.Fatal(err)
	}
	send := exec.CommandContext(t.Context(), client, "send", id, prompt) //nolint:gosec // runs the linked e2e CLI binary
	send.Env = suite.env
	out, err := send.Output()
	if err != nil {
		t.Fatalf("albedo send: %v", err)
	}
	if err := json.Unmarshal(out, &sent); err != nil || !sent.OK {
		t.Fatalf("albedo send: ok=%v err=%v", sent.OK, err)
	}

	waitIdle(t, id, profile, 1)
	reply := strings.Join(messageText(durableHistorySnapshot(t, id)), "\n")
	if !strings.Contains(reply, "echo: "+prompt) {
		t.Fatalf("assistant reply is missing from the transcript; got:\n%s", reply)
	}

	requests := suite.provider.requests(profile)
	if len(requests) == 0 {
		t.Fatalf("provider profile %s received no request", profile)
	}
	request := requests[0]
	if request["model"] != "fixture-model" {
		t.Errorf("provider saw model %v, config specifies fixture-model", request["model"])
	}
	if request["authorization"] != "Bearer fixture-key" {
		t.Errorf("provider saw authorization %v", request["authorization"])
	}
	body, _ := request["body"].(map[string]any)
	if forwarded := lastUserText(body); !strings.Contains(forwarded, prompt) {
		t.Errorf("provider request does not carry the prompt %q: %q", prompt, forwarded)
	}
}
