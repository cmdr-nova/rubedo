//go:build unix

// Persona discovery must not submit a stale choice while a new catalog is loading.
package e2e

import (
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/tui"
	tea "charm.land/bubbletea/v2"
)

func TestTUIPersonaPickerWaitsForItsCurrentCatalog(t *testing.T) {
	providerRoute(t, echoReply)
	t.Parallel()
	driver := driveTUI(t, nil)
	source := filepath.Join(driver.App.Workspace, "reviewer.md")
	if err := os.WriteFile(source, []byte("---\nname: Careful Reviewer\n---\nReview carefully."), 0600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := daemon.ImportPersona(t.Context(), conn(t), driver.App.Workspace, source, ""); err != nil {
		t.Fatal(err)
	}
	driver.Dispatch(tui.PickerSelectMsg{ID: "new"})
	driver.Type("Careful")
	oldChoice := driver.Key(tea.KeyEnter)
	driver.Dispatch(tui.PickerCancelMsg{})

	// Capture the catalog commands themselves, without the terminal entrance animation.
	pending := driver.App.Client.Dispatch(tui.PickerSelectMsg{ID: "new"})
	if view := driver.View(); !strings.Contains(view, "Loading personas") || strings.Contains(view, "Careful Reviewer") {
		t.Fatalf("old choices remained selectable while discovery was pending:\n%s", view)
	}
	if selected := driver.Key(tea.KeyEnter); selected != nil {
		t.Fatalf("enter selected a stale persona while loading: %#v", selected)
	}
	if selected := driver.Send(tui.PickerSelectMsg{ID: "reviewer"}); selected != nil {
		t.Fatalf("a queued old picker selection created a session: %#v", selected)
	}
	driver.Dispatch(tea.KeyPressMsg{Code: tea.KeyEscape})
	current := driver.App.Client.Dispatch(tui.PickerSelectMsg{ID: "new"})
	driver.Update(pending())
	if selected := driver.Key(tea.KeyEnter); selected != nil {
		t.Fatalf("an obsolete catalog reply made the pending picker selectable: %#v", selected)
	}
	driver.Dispatch(current())
	if created := driver.Send(oldChoice); created != nil {
		t.Fatalf("an obsolete selection created a session after the current catalog arrived: %#v", created)
	}
	driver.Type("Careful")
	driver.Update(driver.Send(driver.Key(tea.KeyEnter)))
	t.Cleanup(driver.App.Chat.Close)
	if driver.App.State != tui.AppStateChat || driver.App.ActiveSession == nil || driver.App.ActiveSession.PersonaName() != "Careful Reviewer" || !strings.Contains(driver.View(), "Careful Reviewer") {
		t.Fatalf("the current choice did not open the persona session:\n%s", driver.View())
	}
}

type unavailablePersonaCatalog struct {
	next   http.RoundTripper
	status int
}

func (transport unavailablePersonaCatalog) RoundTrip(request *http.Request) (*http.Response, error) {
	if request.URL.Path == "/extensions/personas/items" {
		status := transport.status
		if status == 0 {
			status = http.StatusServiceUnavailable
		}
		return &http.Response{
			StatusCode: status,
			Header:     http.Header{"Content-Type": []string{"application/problem+json"}},
			Body:       io.NopCloser(strings.NewReader(`{"code":"catalog_unavailable","detail":"persona catalog unavailable"}`)),
			Request:    request,
		}, nil
	}
	return transport.next.RoundTrip(request)
}

func TestTUIPersonaDiscoveryFailureReturnsToVisibleSessionList(t *testing.T) {
	providerRoute(t, echoReply)
	t.Parallel()
	connection, err := daemon.Attach(t.Context(), conn(t).Snapshot(), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(connection.HTTPClient().CloseIdleConnections)
	initial := daemonSession(t, newSession(t, t.TempDir()))
	driver := driveTUIWithConnection(t, &initial, connection)
	t.Cleanup(func() { driver.App.Chat.Close() })
	client := connection.HTTPClient()
	client.Transport = unavailablePersonaCatalog{next: client.Transport}
	driver.Dispatch(tui.ChatNewSessionMsg{})
	if driver.App.State != tui.AppStateSessionPicker || !strings.Contains(driver.View(), "persona catalog unavailable") {
		t.Fatalf("persona discovery failure was hidden in a stale picker:\n%s", driver.View())
	}
	client.Transport = client.Transport.(unavailablePersonaCatalog).next
	driver.Update(driver.createSessionResult(tui.PickerSelectMsg{ID: "new"}))
	if driver.App.State != tui.AppStateChat || driver.App.ActiveSession.ID == initial.ID {
		t.Fatalf("New did not recover after catalog discovery became available:\n%s", driver.View())
	}
}

func TestTUIPersonasExtensionAbsenceKeepsOrdinaryCreation(t *testing.T) {
	providerRoute(t, echoReply)
	t.Parallel()
	connection, err := daemon.Attach(t.Context(), conn(t).Snapshot(), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(connection.HTTPClient().CloseIdleConnections)
	client := connection.HTTPClient()
	client.Transport = unavailablePersonaCatalog{next: client.Transport, status: http.StatusNotFound}
	driver := driveTUIWithConnection(t, nil, connection)
	driver.Update(driver.createSessionResult(tui.PickerSelectMsg{ID: "new"}))
	t.Cleanup(driver.App.Chat.Close)
	if driver.App.State != tui.AppStateChat || driver.App.ActiveSession == nil || driver.App.ActiveSession.PersonaName() != "" {
		t.Fatalf("the optional persona service blocked ordinary creation:\n%s", driver.View())
	}
}
