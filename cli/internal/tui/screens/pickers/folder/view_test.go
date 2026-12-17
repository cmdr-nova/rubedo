// The folder picker in every state a person sees, for the shot gallery. A
// plain test run draws each state and writes nothing.
package folder

import (
	"context"
	"errors"
	"fmt"
	"testing"

	"albedo/cli/internal/terminalclient/chrome"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

const shotHere = "/Users/dawn/proj/albedo"

// shotDeep is a workspace nested deeper than any pane is wide.
const shotDeep = "/Users/dawn/proj/albedo/.jj/workspaces/blockout-review-of-every-tui-screen/cli/internal/tui/testdata"

// folderSessions is the gallery's folder source with its own sessions.
type folderSessions struct {
	*fakeFolders

	sessions []daemon.Session
}

func (f folderSessions) Sessions(context.Context) ([]daemon.Session, error) { return f.sessions, nil }

// busyFolders has n named sessions in workspace.
func busyFolders(workspace string, n int) folderSessions {
	titles := []string{"fix the flaky upload tests", "blockout review of every tui screen", "nix shim carry fix", "cache fade footer", "remote workspaces", "vents pass", "antigravity quota wall", "picker follow-up"}
	sessions := make([]daemon.Session, n)
	for i := range sessions {
		sessions[i] = daemon.Session{ID: fmt.Sprintf("s%d", i), Title: titles[i%len(titles)], Workspace: workspace}
		if i >= len(titles) {
			sessions[i].Title += fmt.Sprintf(" (%d)", i/len(titles)+1)
		}
	}
	return folderSessions{remoteFolders("ready", ""), sessions}
}

func init() {
	session := daemon.Session{ID: "a", Workspace: shotHere}
	right := tea.KeyPressMsg{Code: tea.KeyRight}
	tuishots.Register("folders",
		tuishots.State{Name: "browse", View: folderShot(func() Picker { return NewBrowser(remoteFolders("ready", ""), shotHere, "", tea.Tick) }, "", nil)},
		tuishots.State{Name: "move-session", View: folderShot(func() Picker { return NewPicker(remoteFolders("ready", ""), session, nil, tea.Tick) }, "", nil)},
		tuishots.State{Name: "retry-missing", View: folderShot(func() Picker {
			return NewPicker(remoteFolders("ready", ""), session, &Retry{Missing: "/Users/dawn/proj/gone", Prompt: "fix the bug"}, tea.Tick)
		}, "", nil)},
		tuishots.State{Name: "opening-host", View: folderShot(func() Picker { return NewBrowser(remoteFolders("ready", ""), shotHere, "", tea.Tick) }, "chernobog:", func(m *Picker) {
			delete(m.listings, m.listed)
			host := m.typedHost().hostKey
			m.probes[host] = daemon.HostStatus{Host: host, State: "warming", Step: "staging"}
			m.rebuild()
		})},
		tuishots.State{Name: "listing-host", View: folderShot(func() Picker { return NewBrowser(remoteFolders("ready", ""), shotHere, "", tea.Tick) }, "chernobog:", nil)},
		tuishots.State{Name: "hosts", View: folderShot(func() Picker { return NewBrowser(remoteFolders("ready", ""), shotHere, "", tea.Tick) }, "@", nil)},
		tuishots.State{Name: "listing-failed", View: folderShot(func() Picker { return NewBrowser(remoteFolders("ready", ""), shotHere, "", tea.Tick) }, "/nowhere/", nil)},
		tuishots.State{Name: "host-warming", View: folderShot(func() Picker { return NewBrowser(remoteFolders("warming", ""), shotHere, "", tea.Tick) }, "cher", nil)},
		tuishots.State{Name: "host-needs-sign-in", View: folderShot(func() Picker {
			return NewBrowser(remoteFolders("needs_auth", "Permission denied (publickey)"), shotHere, "", tea.Tick)
		}, "cher", nil)},
		tuishots.State{Name: "host-unreachable", View: folderShot(func() Picker {
			return NewBrowser(remoteFolders("unreachable", "no route to host"), shotHere, "", tea.Tick)
		}, "cher", nil)},
		tuishots.State{Name: "sessions-stepped", View: folderShot(func() Picker { return NewBrowser(remoteFolders("ready", ""), shotHere, "", tea.Tick) }, "", func(m *Picker) {
			*m, _ = m.Update(right)
		})},
		tuishots.State{Name: "sessions-stepped-many", View: folderShot(func() Picker { return NewBrowser(busyFolders(shotHere, 18), shotHere, "", tea.Tick) }, "", func(m *Picker) {
			*m, _ = m.Update(right)
		})},
		tuishots.State{Name: "long-crumb", View: folderShot(func() Picker { return NewBrowser(busyFolders(shotDeep, 2), shotDeep, "", tea.Tick) }, "", nil)},
		tuishots.State{Name: "sessions-failed", View: folderShot(func() Picker { return NewBrowser(remoteFolders("ready", ""), shotHere, "", tea.Tick) }, "", func(m *Picker) {
			m.sessionsError = "daemon did not answer"
		})},
		tuishots.State{Name: "notice", View: folderShot(func() Picker { return NewBrowser(remoteFolders("ready", ""), shotHere, "", tea.Tick) }, "", func(m *Picker) {
			m.Refused(errors.New("chernobog: connection refused"))
		})},
		tuishots.State{Name: "moving", View: folderShot(func() Picker { return NewPicker(remoteFolders("ready", ""), session, nil, tea.Tick) }, "", func(m *Picker) {
			m.moving = true
		})},
	)
}

// folderShot draws the picker built by build, after the first listing has
// settled, then typed query, then setup.
func folderShot(build func() Picker, query string, setup func(*Picker)) func(width, height int) string {
	return func(width, height int) string {
		m := build()
		m.SetSize(width, height)
		m = drainPicker(m, m.Init())
		m = typeText(m, query)
		if setup != nil {
			setup(&m)
		}
		return folderView(&m)
	}
}

func folderView(m *Picker) string {
	return m.Page().Render(m.Width, m.Height, chrome.PageChrome())
}

func TestShotGallery(t *testing.T) { tuishots.RenderGallery(t) }

func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
