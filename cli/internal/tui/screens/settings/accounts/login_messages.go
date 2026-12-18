package accounts

import (
	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
)

type DoneMsg struct {
	Gen      int
	Name     string
	Settings config.Settings
}

type CancelMsg struct{}

// OpenMCPMsg asks the app to open the MCP servers page.
type OpenMCPMsg struct{}

// MCPNeedsSessionMsg is the app's answer when no session is open to edit
// MCP servers in.
type MCPNeedsSessionMsg struct{}

type loginModelsLoadedMsg struct {
	Err    error
	Note   string
	Models []string
	Gen    int
}

// signInsLoadedMsg carries the daemon's sign-ins and accounts, after the first
// read and after every change. Listed holds them only when Loaded; a read that
// failed leaves the rows on screen. Profiles is nil when it was not read.
type signInsLoadedMsg struct {
	Mutation bool
	Loaded   bool
	Err      error
	Profiles *config.Profiles
	// MCP is the configured MCP servers, nil when they were not read.
	MCP    map[string]config.MCPServer
	Listed daemon.SignIns
	Gen    int
}

type signInStartedMsg struct {
	ETag string
	Err  error
	ID   string
	URL  string
	Gen  int
}

type signInStatusMsg struct {
	ETag, Instructions string
	Accounts           []daemon.Account
	URL                string
	Err                error
	ID                 string
	State              string
	Message            string
	Gen                int
}

type signInPollMsg struct {
	ID  string
	Gen int
}

type providerSavedMsg struct {
	Gen      int
	Err      error
	Name     string
	Settings config.Settings
}

type (
	pickSelectMsg struct{ ID string }
	pickCancelMsg struct{}
)

// IsSignInReply identifies sign-in replies that can arrive after the screen has closed.
func IsSignInReply(msg tea.Msg) bool {
	switch msg.(type) {
	case signInStartedMsg, signInStatusMsg, signInPollMsg:
		return true
	}
	return false
}
