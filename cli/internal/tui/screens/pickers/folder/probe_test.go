// A host probe the daemon is still running says what it is doing, such as
// copying the kernel over. The picker must keep that step while the host
// warms and drop it once the probe settles.
package folder

import (
	"strings"
	"testing"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
)

func TestFolderPickerShowsAProbesStepUntilItSettles(t *testing.T) {
	m := NewBrowser(remoteFolders("ready", ""), shotHere, "", tea.Tick)
	m.SetSize(120, 30)
	// The commands are not run: no listing arrives, so the pane shows the host
	// being reached, and only the poll answers below change its state.
	for _, r := range "chernobog:" {
		m, _ = m.Update(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	host := m.typedHost().hostKey
	if m.probe(host).State != "warming" {
		t.Fatalf("typing a host did not start warming it: %+v", m.probe(host))
	}
	label := m.labelOf(host)
	m, _ = m.Update(hostStatusMsg{Gen: m.sessionsGeneration, Host: host, Status: daemon.HostStatus{Host: host, State: "probing", Step: "staging"}})
	if p := m.probe(host); p.State != "warming" || p.Step != "staging" {
		t.Fatalf("a probe still staging was kept as %+v", p)
	}
	if !strings.Contains(folderView(&m), chrome.ReachingText(label, "staging")) {
		t.Fatalf("the picker does not show the probe's step:\n%s", folderView(&m))
	}
	m, _ = m.Update(hostStatusMsg{Gen: m.sessionsGeneration, Host: host, Status: daemon.HostStatus{Host: host, State: "ready", Home: "/home/mayer"}})
	if p := m.probe(host); p.State != "ready" || p.Step != "" {
		t.Fatalf("a settled probe kept %+v", p)
	}
	if strings.Contains(folderView(&m), chrome.ReachingText(label, "staging")) {
		t.Fatalf("a settled host still shows its staging step:\n%s", folderView(&m))
	}
}
