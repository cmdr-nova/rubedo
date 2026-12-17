package personas

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os/exec"
	"slices"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/tui/screens/screenstate"
)

// PageModel edits catalog definitions, never a session's pinned copy.
type PageModel struct {
	screenstate.PageStatus
	widgets.ListView

	conn                               *daemon.Connection
	editorCommand                      func(bin string, args ...string) *exec.Cmd
	workspace                          string
	items                              []daemon.Persona
	draft                              *personaDraft
	confirm                            chrome.Confirm
	global, opening, loaded, graphemes bool
}

type personaDraft struct {
	Definition                 daemon.PersonaDefinition
	ETag, Original, Text, Path string
	Readable                   bool
}

type personasPageLoadedMsg struct {
	Err   error
	Items []daemon.Persona
	Gen   int
}
type personaEditLoadedMsg struct {
	Err                 error
	ID, Workspace, ETag string
	Definition          daemon.PersonaDefinition
	Gen                 int
}
type personaEditorFinishedMsg struct {
	Err        error
	Text, Path string
	Gen        int
	Read       bool
}
type personaPageSavedMsg struct {
	Err        error
	Definition daemon.PersonaDefinition
	Gen        int
}

// PageDoneMsg requests closing the catalog editor page.
type PageDoneMsg struct{ Gen int }

// NewPage creates a persona catalog editor for the active workspace.
func NewPage(conn *daemon.Connection, workspace string, graphemes bool, editorCommand func(bin string, args ...string) *exec.Cmd) PageModel {
	return PageModel{
		PageStatus:    screenstate.NewPageStatus(true),
		ListView:      widgets.NewListView("Search personas"),
		conn:          conn,
		editorCommand: editorCommand,
		workspace:     workspace,
		graphemes:     graphemes,
	}
}

// MatchesGeneration reports whether gen belongs to the current screen instance.
func (m *PageModel) MatchesGeneration(gen int) bool { return gen == m.Generation }

func (m *PageModel) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
}

func (m *PageModel) scope() string {
	if m.global {
		return ""
	}
	return m.workspace
}

func (m *PageModel) Init() tea.Cmd { return m.loadCmd() }

func (m *PageModel) loadCmd() tea.Cmd {
	conn, scope, gen := m.conn, m.scope(), m.Generation
	return func() tea.Msg {
		items, err := daemon.ListPersonas(context.Background(), conn, scope)
		return personasPageLoadedMsg{Items: items, Err: err, Gen: gen}
	}
}

func (m *PageModel) setItems(items []daemon.Persona) {
	m.items = items
	rows := make([]widgets.ListRow, len(items))
	for i, item := range items {
		rows[i] = personaEntry(item)
	}
	m.SetRows(rows)
}

func (m *PageModel) current() (daemon.Persona, bool) {
	row, ok := m.HighlightedListRow()
	if !ok {
		return daemon.Persona{}, false
	}
	i := slices.IndexFunc(m.items, func(p daemon.Persona) bool { return personaKey(p) == row.Key })
	if i < 0 {
		return daemon.Persona{}, false
	}
	return m.items[i], true
}

func personaKey(p daemon.Persona) string { return p.Workspace + "\n" + p.ID }

func (m *PageModel) Update(msg tea.Msg) (PageModel, tea.Cmd) {
	switch msg := msg.(type) {
	case personasPageLoadedMsg:
		if !m.Settle(msg.Gen, msg.Err, &m.Loading) {
			return *m, nil
		}
		m.loaded = true
		m.setItems(msg.Items)
	case personaEditLoadedMsg:
		return m.handleEditLoaded(msg)
	case personaEditorFinishedMsg:
		return m.handleEditorFinished(msg)
	case personaPageSavedMsg:
		return m.handlePageSaved(msg)
	case tea.KeyPressMsg:
		return m.key(msg)
	case tea.PasteMsg:
		if !m.Loading && !m.opening && !m.Saving && m.draft == nil && !m.confirm.Asking() {
			cmd := m.UpdateList(msg)
			return *m, cmd
		}
	}
	return *m, nil
}

func (m *PageModel) handleEditLoaded(msg personaEditLoadedMsg) (PageModel, tea.Cmd) {
	if msg.Gen != m.Generation || !m.opening {
		return *m, nil
	}
	if msg.Err != nil {
		m.opening, m.Error = false, msg.Err.Error()
		return *m, nil
	}
	if msg.Definition.ID != msg.ID || msg.Definition.Workspace != msg.Workspace {
		m.opening = false
		m.Error = "The selected persona changed scope or was archived. Refresh the catalog before editing."
		return *m, nil
	}
	text, err := formatDocument(msg.Definition)
	if err != nil {
		m.opening, m.Error = false, err.Error()
		return *m, nil
	}
	m.draft = &personaDraft{Definition: msg.Definition, ETag: msg.ETag, Original: text, Text: text}
	return *m, m.editorCmd()
}

func (m *PageModel) handleEditorFinished(msg personaEditorFinishedMsg) (PageModel, tea.Cmd) {
	if msg.Gen != m.Generation || m.draft == nil || !m.opening {
		return *m, nil
	}
	m.opening, m.draft.Path, m.draft.Readable = false, msg.Path, msg.Read
	if msg.Read {
		m.draft.Text = msg.Text
	}
	if msg.Err != nil {
		m.Error = msg.Err.Error()
	} else if msg.Read && m.draft.Text == m.draft.Original {
		path := m.draft.Path
		m.draft, m.Notice = nil, "No changes made."
		return *m, discardPersonaDraftCmd(path)
	}
	return *m, nil
}

func (m *PageModel) handlePageSaved(msg personaPageSavedMsg) (PageModel, tea.Cmd) {
	if msg.Gen != m.Generation || !m.Saving {
		return *m, nil
	}
	m.Saving = false
	if msg.Err != nil {
		m.Error = msg.Err.Error()
		if problem, ok := errors.AsType[*daemon.APIError](msg.Err); ok && problem.StatusCode == http.StatusPreconditionFailed {
			m.Error = "Persona changed. Copy recovery file, then discard and reopen latest."
		}
	} else {
		m.draft = nil
		m.Notice = fmt.Sprintf("Saved %s · revision %d. Existing sessions keep their pinned version.", msg.Definition.Name, msg.Definition.Revision)
	}
	// Read the catalog after success or refusal, without blessing a draft's old ETag.
	m.Loading, m.Generation = true, screenstate.NextGeneration()
	return *m, m.loadCmd()
}

func (m *PageModel) key(msg tea.KeyPressMsg) (PageModel, tea.Cmd) {
	if m.Saving || m.opening {
		// An editor or save already owns the operation. It cannot be cancelled by leaving.
		return *m, nil
	}
	if m.confirm.Asking() {
		return m.confirmKey(msg)
	}
	key := msg.String()
	if m.draft != nil {
		return m.draftKey(key)
	}
	if key == "esc" || key == "ctrl+c" {
		gen := m.Generation
		return *m, func() tea.Msg { return PageDoneMsg{Gen: gen} }
	}
	if m.Loading {
		return *m, nil
	}
	return m.browseKey(msg)
}

func (m *PageModel) confirmKey(msg tea.KeyPressMsg) (PageModel, tea.Cmd) {
	if !m.confirm.Key(msg) {
		return *m, nil
	}
	path := m.draft.Path
	m.draft, m.Error = nil, ""
	m.confirm.Dismiss()
	return *m, discardPersonaDraftCmd(path)
}

func (m *PageModel) draftKey(key string) (PageModel, tea.Cmd) {
	switch key {
	case "ctrl+e":
		m.opening, m.Error = true, ""
		return *m, m.editorCmd()
	case "enter":
		return m.saveDraft()
	case "esc", "ctrl+c":
		m.confirm.Ask("discard", "", "discard draft", "Discard this unsaved persona draft? The catalog stays unchanged.")
	}
	return *m, nil
}

func (m *PageModel) saveDraft() (PageModel, tea.Cmd) {
	if !m.draft.Readable {
		m.Error = "The editor file could not be read. Reopen it before saving; the recovery file is retained."
		return *m, nil
	}
	if m.Loading {
		return *m, nil
	}
	if m.draft.Text == m.draft.Original {
		path := m.draft.Path
		m.draft, m.Error, m.Notice = nil, "", "No changes made."
		return *m, discardPersonaDraftCmd(path)
	}
	draft, err := parseDocument(m.draft.Text, m.draft.Definition.Workspace)
	if err != nil {
		m.Error = err.Error()
		return *m, nil
	}
	m.Saving, m.Error, m.Notice = true, "", ""
	conn, original, gen := m.conn, *m.draft, m.Generation
	return *m, func() tea.Msg {
		saved, _, err := daemon.SavePersona(context.Background(), conn, original.Definition.Workspace, original.Definition.ID, original.ETag, draft)
		if err == nil {
			removePersonaDraft(original.Path)
		}
		return personaPageSavedMsg{Definition: saved, Err: err, Gen: gen}
	}
}

func (m *PageModel) browseKey(msg tea.KeyPressMsg) (PageModel, tea.Cmd) {
	switch msg.String() {
	case "ctrl+r":
		m.Loading, m.Error, m.Notice, m.Generation = true, "", "", screenstate.NextGeneration()
		return *m, m.loadCmd()
	case "ctrl+g":
		if m.workspace == "" {
			return *m, nil
		}
		m.global = !m.global
		m.Loading, m.loaded, m.Error, m.Notice, m.Generation = true, false, "", "", screenstate.NextGeneration()
		m.setItems(nil)
		return *m, m.loadCmd()
	case "enter", "ctrl+e":
		return m.openSelectedPersona()
	}
	cmd := m.UpdateList(msg)
	return *m, cmd
}

func (m *PageModel) openSelectedPersona() (PageModel, tea.Cmd) {
	item, ok := m.current()
	if !ok {
		return *m, nil
	}
	m.opening, m.Error, m.Notice, m.Generation = true, "", "", screenstate.NextGeneration()
	conn, gen := m.conn, m.Generation
	return *m, func() tea.Msg {
		definition, etag, err := daemon.GetPersona(context.Background(), conn, item.Workspace, item.ID)
		return personaEditLoadedMsg{ID: item.ID, Workspace: item.Workspace, Definition: definition, ETag: etag, Err: err, Gen: gen}
	}
}
