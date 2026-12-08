// The folder picker in every state a person sees, for the shot gallery. A
// plain test run draws each state and writes nothing.
package tui

import (
	"context"
	"errors"
	"fmt"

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
		tuishots.State{Name: "browse", View: folderShot(func() FolderPicker { return NewFolderBrowser(remoteFolders("ready", ""), shotHere, "") }, "", nil)},
		tuishots.State{Name: "move-session", View: folderShot(func() FolderPicker { return NewFolderPicker(remoteFolders("ready", ""), session, nil) }, "", nil)},
		tuishots.State{Name: "retry-missing", View: folderShot(func() FolderPicker {
			return NewFolderPicker(remoteFolders("ready", ""), session, &WorkspaceRetry{Missing: "/Users/dawn/proj/gone", Prompt: "fix the bug"})
		}, "", nil)},
		tuishots.State{Name: "opening-host", View: folderShot(func() FolderPicker { return NewFolderBrowser(remoteFolders("ready", ""), shotHere, "") }, "chernobog:", func(m *FolderPicker) {
			delete(m.listings, m.listed)
			host := m.typedHost().hostKey
			m.probes[host] = daemon.HostStatus{Host: host, State: "warming", Step: "staging"}
			m.rebuild()
		})},
		tuishots.State{Name: "listing-host", View: folderShot(func() FolderPicker { return NewFolderBrowser(remoteFolders("ready", ""), shotHere, "") }, "chernobog:", nil)},
		tuishots.State{Name: "hosts", View: folderShot(func() FolderPicker { return NewFolderBrowser(remoteFolders("ready", ""), shotHere, "") }, "@", nil)},
		tuishots.State{Name: "listing-failed", View: folderShot(func() FolderPicker { return NewFolderBrowser(remoteFolders("ready", ""), shotHere, "") }, "/nowhere/", nil)},
		tuishots.State{Name: "host-warming", View: folderShot(func() FolderPicker { return NewFolderBrowser(remoteFolders("warming", ""), shotHere, "") }, "cher", nil)},
		tuishots.State{Name: "host-needs-sign-in", View: folderShot(func() FolderPicker {
			return NewFolderBrowser(remoteFolders("needs_auth", "Permission denied (publickey)"), shotHere, "")
		}, "cher", nil)},
		tuishots.State{Name: "host-unreachable", View: folderShot(func() FolderPicker {
			return NewFolderBrowser(remoteFolders("unreachable", "no route to host"), shotHere, "")
		}, "cher", nil)},
		tuishots.State{Name: "sessions-stepped", View: folderShot(func() FolderPicker { return NewFolderBrowser(remoteFolders("ready", ""), shotHere, "") }, "", func(m *FolderPicker) {
			*m, _ = m.Update(right)
		})},
		tuishots.State{Name: "sessions-stepped-many", View: folderShot(func() FolderPicker { return NewFolderBrowser(busyFolders(shotHere, 18), shotHere, "") }, "", func(m *FolderPicker) {
			*m, _ = m.Update(right)
		})},
		tuishots.State{Name: "long-crumb", View: folderShot(func() FolderPicker { return NewFolderBrowser(busyFolders(shotDeep, 2), shotDeep, "") }, "", nil)},
		tuishots.State{Name: "sessions-failed", View: folderShot(func() FolderPicker { return NewFolderBrowser(remoteFolders("ready", ""), shotHere, "") }, "", func(m *FolderPicker) {
			m.sessionsError = "daemon did not answer"
		})},
		tuishots.State{Name: "notice", View: folderShot(func() FolderPicker { return NewFolderBrowser(remoteFolders("ready", ""), shotHere, "") }, "", func(m *FolderPicker) {
			m.Refused(errors.New("chernobog: connection refused"))
		})},
		tuishots.State{Name: "moving", View: folderShot(func() FolderPicker { return NewFolderPicker(remoteFolders("ready", ""), session, nil) }, "", func(m *FolderPicker) {
			m.moving = true
		})},
	)
}

// folderShot draws the picker built by build, after the first listing has
// settled, then typed query, then setup.
func folderShot(build func() FolderPicker, query string, setup func(*FolderPicker)) func(width, height int) string {
	return func(width, height int) string {
		m := build()
		m.SetSize(width, height)
		m = drainPicker(m, m.Init())
		m = typeText(m, query)
		if setup != nil {
			setup(&m)
		}
		return m.View()
	}
}
