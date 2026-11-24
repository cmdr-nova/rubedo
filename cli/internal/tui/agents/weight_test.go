package agents

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"

	"github.com/charmbracelet/x/ansi"
)

// The graph weighs what the daemon counted: bytes of a letter or of an
// agent's output, never a token estimate, and says so in its labels. Only a
// provider's own report is worded as tokens.
func TestAgentsGraphWeighsBytesAndLabelsThem(t *testing.T) {
	m := agentsShotModel(120, 30)
	m.apply(daemon.AgentEvent{Type: "mail", From: "lead", To: "coder", Kind: "message", Bytes: 3000})
	if len(m.packets) != 1 || m.packets[0].bytes != 3000 {
		t.Fatalf("a 3000-byte letter should travel as 3000, got %+v", m.packets)
	}
	m.apply(daemon.AgentEvent{Type: "activity", Session: "coder", Running: true, Activity: &daemon.Activity{OutputUTF8Bytes: 12_345, OutputScalars: 10_000, Lines: []struct {
		Kind string `json:"kind"`
		Text string `json:"text"`
	}{}}})
	if got := m.nodes["coder"].outputBytes; got != 12_345 {
		t.Fatalf("output bytes = %d, want the daemon's 12345", got)
	}
	m.nodes["coder"].usage = &daemon.Usage{PromptTokens: new(48_200), CompletionTokens: new(1_200)}
	m.selected = "coder"
	view := ansi.Strip(m.View())
	for _, want := range []string{"12.3kB", "out", "last call 48.2k in · 1.2k out tok"} {
		if !strings.Contains(view, want) {
			t.Errorf("view lacks %q:\n%s", want, view)
		}
	}
	if strings.Contains(view, "▴12") && strings.Contains(view, "tok") && !strings.Contains(view, "last call") {
		t.Errorf("the graph still labels an estimate as tokens:\n%s", view)
	}
}
