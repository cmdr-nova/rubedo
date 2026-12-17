// Package localprompt handles extension questions that require local user consent.
package localprompt

import (
	"context"
	"encoding/json"
	"errors"
	"os/exec"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// Context identifies the session and the machine on which it runs.
type Context struct {
	SessionID  string
	Workspace  string
	Generation int64
	Local      bool
}

// Result is a status or approval reply for a particular request.
type Result struct {
	Err      error
	Envrc    string
	Context  Context
	Allow    bool
	revision int
}

type Model struct {
	file     string
	context  Context
	revision int
	enabled  bool
}

func (m *Model) Pending() bool { return m.file != "" }

// Sync starts a probe on enablement or a move. Repeated session snapshots
// must not bring back a dismissed question.
func (m *Model) Sync(ctx Context, selected func(string) bool) tea.Cmd {
	enabled := selected("direnv")
	if enabled == m.enabled && ctx == m.context {
		return nil
	}
	m.enabled = enabled
	return m.Moved(ctx)
}

func (m *Model) Moved(ctx Context) tea.Cmd {
	m.context = ctx
	m.revision++
	m.file = ""
	// Approval belongs to the person on this machine. Both the daemon
	// and the workspace must be local, even for the status probe.
	if host, _ := daemon.SplitLocation(ctx.Workspace); !m.enabled || !ctx.Local || host != "" {
		return nil
	}
	request := m.Request()
	return func() tea.Msg {
		request.Envrc, request.Err = blockedEnvrc(request.Context.Workspace)
		return request
	}
}

func (m *Model) Request() Result {
	return Result{Context: m.context, revision: m.revision}
}

// blockedEnvrc is the .envrc direnv would load for dir but blocks until it is
// allowed; "" when there is none, direnv allows or denies it, or direnv is not
// installed.
func blockedEnvrc(dir string) (string, error) {
	if _, err := exec.LookPath("direnv"); err != nil {
		return "", nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, "direnv", "status", "--json")
	command.Dir = dir
	out, err := command.Output()
	if err != nil {
		return "", err
	}
	var status struct {
		State struct {
			FoundRC *struct {
				Path    string `json:"path"`
				Allowed int    `json:"allowed"` // 0 allowed, 1 blocked, 2 denied
			} `json:"foundRC"`
		} `json:"state"`
	}
	if err := json.Unmarshal(out, &status); err != nil {
		return "", err
	}
	if found := status.State.FoundRC; found != nil && found.Allowed == 1 {
		return found.Path, nil
	}
	return "", nil
}

// Answer handles a key while the question is open over an empty
// composer: y runs `direnv allow`, n (or esc) puts the question away until
// the chat opens again, as direnv asks again at the next cd. Other typing is
// held back, so the first letter of a prompt never answers by accident; keys
// that type nothing pass on.
func (m *Model) Answer(msg tea.KeyPressMsg) (tea.Cmd, bool) {
	switch {
	case strings.EqualFold(msg.Text, "y"):
		return m.allowEnvrc(), true
	case strings.EqualFold(msg.Text, "n"), msg.String() == "esc":
		m.file = ""

		return nil, true
	case msg.Text != "":
		return nil, true
	}
	return nil, false
}

func (m *Model) allowEnvrc() tea.Cmd {
	request := m.Request()
	request.Allow, request.Envrc = true, m.file
	m.file = ""

	return func() tea.Msg {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		//nolint:gosec // G204: runs fixed direnv allow command on the user-approved workspace .envrc path
		out, err := exec.CommandContext(ctx, "direnv", "allow", request.Envrc).CombinedOutput()
		if said := strings.TrimSpace(string(out)); err != nil && said != "" {
			err = errors.New(said)
		}
		request.Err = err
		return request
	}
}

// Update returns a transient confirmation or a failure for the chat to display.
func (m *Model) Update(ctx Context, msg Result) (string, error) {
	if !m.enabled || msg.revision != m.revision || msg.Context != ctx || ctx != m.context {
		return "", nil
	}
	if msg.Allow {
		if msg.Err != nil {
			return "", errors.New("direnv allow " + msg.Envrc + " failed: " + msg.Err.Error())
		}
		return "allowed " + msg.Envrc + " · jobs load it from the next run()", nil
	}
	if msg.Err == nil {
		m.file = msg.Envrc
	}
	return "", nil
}

// Rows is the question above the composer: one row, or two when the
// keys do not fit beside it.
func (m *Model) Rows(width int) []string {
	if m.file == "" {
		return nil
	}
	question := "this folder's .envrc is blocked · direnv allow it for run() jobs?"
	keys := chrome.KeyHints(chrome.Hint{Key: "y", Does: "allow"}, chrome.Hint{Key: "n", Does: "not now"})
	if ansi.StringWidth(question)+3+ansi.StringWidth(keys) <= width {
		return []string{chrome.DefaultStyles.Warning.Render(question) + "   " + keys}
	}
	return []string{
		chrome.DefaultStyles.Warning.Render(ansi.Truncate(question, width, "…")),
		ansi.Truncate(keys, width, "…"),
	}
}
