package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

func TestMCPOAuthDisabledDisablesSignIn(t *testing.T) {
	off := false
	on := true
	disabled := capabilityItem{
		ID:     "plain",
		Title:  "plain",
		Detail: "http · https://plain.example/mcp",
		Server: config.MCPServer{
			Type:  "http",
			URL:   "https://plain.example/mcp",
			OAuth: &off,
		},
		Secrets: daemon.MCPSecretNames{
			Auth: daemon.MCPAuth{State: "signed_in", Account: "stale@example.com", ClientIssuer: "https://auth.example"},
		},
	}
	enabled := capabilityItem{
		ID:     "oauth",
		Title:  "oauth",
		Detail: "http · https://oauth.example/mcp",
		Server: config.MCPServer{
			Type:  "http",
			URL:   "https://oauth.example/mcp",
			OAuth: &on,
		},
	}
	defaulted := capabilityItem{
		ID:     "default",
		Title:  "default",
		Detail: "http · https://default.example/mcp",
		Server: config.MCPServer{
			Type: "http",
			URL:  "https://default.example/mcp",
		},
	}

	if canSignIn(disabled) {
		t.Fatal("oauth: false server must not be sign-in capable")
	}
	if !canSignIn(enabled) || !canSignIn(defaulted) {
		t.Fatal("oauth: true or omitted HTTP server must stay sign-in capable")
	}

	oauthRows := capabilityItem{ID: "oauth", Server: config.MCPServer{Type: "http", URL: "https://oauth.example/mcp", OAuth: &on}, Secrets: daemon.MCPSecretNames{Auth: daemon.MCPAuth{State: "signed_in", ClientIssuer: "https://auth.example"}}}
	issuerRows := strings.Join((&CapabilityPageModel{}).signInRows(oauthRows, 60), "\n")
	if !strings.Contains(issuerRows, "issuer") || !strings.Contains(issuerRows, "https://auth.example") {
		t.Fatalf("configured OAuth issuer missing from sign-in rows: %q", issuerRows)
	}

	m := capsModel("mcp", 100, 30, []capabilityItem{disabled}, true, nil)
	if hints := m.signInHints(disabled); len(hints) != 0 {
		t.Fatalf("oauth: false server advertised sign-in hints: %+v", hints)
	}
	rows := strings.Join(m.signInRows(disabled, 60), "\n")
	if !strings.Contains(rows, "none") || strings.Contains(rows, "stale@example.com") {
		t.Fatalf("unexpected sign-in rows for oauth: false server: %q", rows)
	}

	// ctrl+l must not start a sign-in, and ctrl+u must not ask to sign out.
	m, cmd := m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	if m.SignIn != nil || cmd != nil {
		t.Fatalf("ctrl+l started sign-in for oauth: false server: %+v", m.SignIn)
	}
	m, cmd = m.Update(tea.KeyPressMsg{Code: 'u', Mod: tea.ModCtrl})
	if m.Confirming() || cmd != nil {
		t.Fatal("ctrl+u prompted sign-out for oauth: false server")
	}
}

// A sign-in the daemon ended as it started, as a refused client
// registration does, shows the daemon's reason at once and runs nothing, so
// no browser opens.
func TestASignInThatCouldNotStartSaysWhy(t *testing.T) {
	item := capabilityItem{ID: "oauth", Title: "oauth", Detail: "http · https://oauth.example/mcp", Server: config.MCPServer{Type: "http", URL: "https://oauth.example/mcp"}}
	m := capsModel("mcp", 120, 40, []capabilityItem{item}, true, nil)
	m, _ = m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	reason := "client registration was refused (invalid_client_metadata)"
	m, cmd := m.Update(mcpSignInStartedMsg{Server: "oauth", Started: daemon.StartedSignIn{ID: "login-1", Failure: reason}})
	if m.SignIn != nil || !strings.Contains(m.Error, reason) || cmd != nil {
		t.Fatalf("sign-in %+v, error %q, a command ran: %v", m.SignIn, m.Error, cmd != nil)
	}
}

// A failure the daemon reports reaches the terminal as text: its escape
// sequences, control characters and direction marks are not written.
func TestAPageFailureWritesNoEscapes(t *testing.T) {
	m := capsModel("mcp", 120, 40, []capabilityItem{{ID: "docs", Title: "docs", Detail: "http · https://docs.example/mcp"}}, true, nil)
	m.Error = "refused \x1b]52;c;aGk=\a\x1b[31mred\u202eevil\rback"
	view := m.View()
	for _, hidden := range []string{"\x1b]52", "\a", "\u202e", "\r", "\x1b[31mred"} {
		if strings.Contains(view, hidden) {
			t.Fatalf("the page wrote %q: %q", hidden, view)
		}
	}
	if !strings.Contains(ansi.Strip(view), "refused") {
		t.Fatalf("the failure is not shown: %q", ansi.Strip(view))
	}
}
