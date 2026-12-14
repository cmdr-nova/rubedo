package tui

import (
	"context"
	"fmt"
	"time"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/tui/chrome"

	tea "charm.land/bubbletea/v2"
)

// An MCP server that asks for OAuth signs in through the daemon's browser
// sign-in (PUT /auth/logins with provider mcp:<server>); the page opens the
// authorize URL, shows it for a terminal without a browser, and polls until
// the daemon has the tokens.

const actionSignOut = "sign-out"

// mcpSignIn is the browser sign-in in flight for one server.
type mcpSignIn struct {
	Server, ID, URL, Message string
}

type mcpSignInStartedMsg struct {
	Err     error
	Started daemon.StartedSignIn
	Server  string
}

type mcpSignInPolledMsg struct {
	Err    error
	ID     string
	Status daemon.SignInStatus
}

// signInPollEvery is how often the page asks whether the browser finished.
const signInPollEvery = time.Second

// canSignIn is whether the row is an HTTP server the user may sign in to.
func canSignIn(item capabilityItem) bool {
	return item.Server.Type == "http" &&
		(item.Server.OAuth == nil || *item.Server.OAuth) &&
		item.Server.BearerTokenEnvVar == "" &&
		!item.Secrets.BearerToken
}

func (m *CapabilityPageModel) startSignIn(item capabilityItem) (CapabilityPageModel, tea.Cmd) {
	m.Error, m.Notice = "", ""
	m.setSignIn(&mcpSignIn{Server: item.ID, Message: "starting the sign-in"})
	conn, name := m.Conn, item.ID
	return *m, func() tea.Msg {
		started, err := daemon.StartMCPSignIn(context.Background(), conn, name)
		return mcpSignInStartedMsg{Server: name, Started: started, Err: err}
	}
}

func (m *CapabilityPageModel) signInStarted(msg mcpSignInStartedMsg) (CapabilityPageModel, tea.Cmd) {
	if m.SignIn == nil || m.SignIn.Server != msg.Server {
		return *m, nil
	}
	if msg.Err != nil {
		m.setSignIn(nil)
		m.Error = msg.Err.Error()
		return *m, nil
	}
	if msg.Started.Failure != "" {
		m.setSignIn(nil)
		m.Error = "Sign-in failed: " + msg.Started.Failure
		return *m, nil
	}
	m.setSignIn(&mcpSignIn{Server: msg.Server, ID: msg.Started.ID, URL: msg.Started.URL, Message: "waiting for the browser"})
	url, open := msg.Started.URL, m.openBrowser
	return *m, tea.Batch(func() tea.Msg {
		if open != nil {
			open(url)
		}
		return nil
	}, m.pollSignIn(msg.Started.ID))
}

func (m *CapabilityPageModel) pollSignIn(id string) tea.Cmd {
	conn := m.Conn
	return tea.Tick(signInPollEvery, func(time.Time) tea.Msg {
		status, err := daemon.PollSignIn(context.Background(), conn, id)
		return mcpSignInPolledMsg{ID: id, Status: status, Err: err}
	})
}

func (m *CapabilityPageModel) signInPolled(msg mcpSignInPolledMsg) (CapabilityPageModel, tea.Cmd) {
	if m.SignIn == nil || m.SignIn.ID != msg.ID {
		return *m, nil
	}
	if msg.Err != nil {
		m.setSignIn(nil)
		m.Error = msg.Err.Error()
		return *m, nil
	}
	switch msg.Status.State {
	case "waiting", "exchanging":
		if msg.Status.Message != "" {
			m.setSignIn(&mcpSignIn{Server: m.SignIn.Server, ID: msg.ID, URL: m.SignIn.URL, Message: msg.Status.Message})
		}
		return *m, m.pollSignIn(msg.ID)
	case "complete":
		m.Notice, m.noticeWarns = fmt.Sprintf("Signed in to %s. The session can use its tools on its next turn.", m.SignIn.Server), false
		m.setSignIn(nil)
		m.Loading, m.Generation = true, nextPageGeneration()
		return *m, tea.Batch(m.loadCmd(m.Generation), func() tea.Msg { return CapabilityPageChangedMsg{} })
	default:
		m.Error = "Sign-in " + msg.Status.State + ": " + msg.Status.Message
		m.setSignIn(nil)
		return *m, nil
	}
}

// setSignIn replaces the sign-in in flight and redraws the rows whose pane
// shows it.
func (m *CapabilityPageModel) setSignIn(signIn *mcpSignIn) {
	m.SignIn = signIn
	m.refreshRows()
}

// cancelSignIn stops waiting for the browser and closes the daemon's listener.
func (m *CapabilityPageModel) cancelSignIn() (CapabilityPageModel, tea.Cmd) {
	id, conn := m.SignIn.ID, m.Conn
	m.setSignIn(nil)
	if id == "" {
		return *m, nil
	}
	return *m, func() tea.Msg {
		_ = daemon.CancelSignIn(context.Background(), conn, id)
		return nil
	}
}

func (m *CapabilityPageModel) signOutCmd(name string, gen int) tea.Cmd {
	conn, etag := m.Conn, m.MCPETag
	return func() tea.Msg {
		err := daemon.SignOutMCP(context.Background(), conn, name, etag)
		return capabilitySavedMsg{Gen: gen, Err: err, Notice: "Signed out of " + name + "."}
	}
}

// signInRows are the pane's sign-in facts for an HTTP server: a sign-in in
// flight with the URL to open by hand, or where the saved one stands.
func (m *CapabilityPageModel) signInRows(item capabilityItem, width int) []string {
	if signIn := m.SignIn; signIn != nil && signIn.Server == item.ID {
		return activeMCPSignInRows(signIn, width)
	}
	if mcpOAuthDisabledWithoutBearer(item) {
		return factRows("sign-in", "none", width)
	}
	if !canSignIn(item) {
		return nil
	}
	text, ok := mcpSignInStatusText(item.Secrets)
	if !ok {
		return nil
	}
	lines := factRows("sign-in", text, width)
	if item.Secrets.Auth.ClientIssuer != "" {
		lines = append(lines, factRows("issuer", item.Secrets.Auth.ClientIssuer, width)...)
	}
	if item.Secrets.Auth.StepUp != "" {
		lines = append(lines, factRows("needs", "wider access: "+item.Secrets.Auth.StepUp, width)...)
	}
	return lines
}

func activeMCPSignInRows(signIn *mcpSignIn, width int) []string {
	lines := factRows("sign-in", "signing in · "+signIn.Message, width)
	if signIn.URL != "" {
		lines = append(lines, factRows("open", signIn.URL, width)...)
	}
	return lines
}

func mcpOAuthDisabledWithoutBearer(item capabilityItem) bool {
	return item.Server.OAuth != nil && !*item.Server.OAuth && item.Server.BearerTokenEnvVar == "" && !item.Secrets.BearerToken
}

func mcpSignInStatusText(secrets daemon.MCPSecretNames) (string, bool) {
	auth := secrets.Auth
	switch auth.State {
	case "signed_in":
		text := "signed in"
		if auth.Account != "" {
			text += " as " + auth.Account
		}
		if !auth.ExpiresAt.IsZero() {
			text += " · token renews " + auth.ExpiresAt.Local().Format("15:04")
		}
		return text, true
	case "needs_sign_in":
		text := "needs sign-in"
		if auth.Reason != "" {
			text += " · " + auth.Reason
		}
		return text, true
	case "signed_out":
		return "signed out", true
	default:
		return "", false
	}
}

// signInHints are the sign-in keys the highlighted server answers.
func (m *CapabilityPageModel) signInHints(item capabilityItem) []chrome.Hint {
	switch {
	case m.SignIn != nil:
		return []chrome.Hint{{Key: "esc", Does: "cancel sign-in"}}
	case !canSignIn(item):
		return nil
	case item.Secrets.Auth.State == "signed_in" && item.Secrets.Auth.StepUp == "":
		return []chrome.Hint{{Key: "ctrl+l", Does: "sign in again"}, {Key: "ctrl+u", Does: "sign out"}}
	case item.Secrets.Auth.State == "signed_in":
		return []chrome.Hint{{Key: "ctrl+l", Does: "grant access"}, {Key: "ctrl+u", Does: "sign out"}}
	default:
		return []chrome.Hint{{Key: "ctrl+l", Does: "sign in"}}
	}
}
