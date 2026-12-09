package tui

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/tui/chrome"
)

// PersonasPageModel edits catalog definitions, never a session's pinned copy.
type PersonasPageModel struct {
	pageStatus
	listView

	Conn                               *daemon.Connection
	Workspace                          string
	Items                              []daemon.Persona
	Draft                              *personaDraft
	confirm                            chrome.Confirm
	Global, Opening, Loaded, Graphemes bool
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
type PersonasPageDoneMsg struct{ Gen int }

func NewPersonasPageModel(conn *daemon.Connection, workspace string) PersonasPageModel {
	m := PersonasPageModel{Conn: conn, Workspace: workspace, pageStatus: newPageStatus(true), listView: newListView("Search personas")}
	m.Empty = "No personas in this scope. Create one in web Settings or import a Markdown file with albedo personas import."
	return m
}

func (m *PersonasPageModel) SetSize(width, height int) {
	m.pageStatus.SetSize(width, height)
	m.setSize(width, height)
}

func (m *PersonasPageModel) scope() string {
	if m.Global {
		return ""
	}
	return m.Workspace
}
func (m *PersonasPageModel) Init() tea.Cmd { return m.loadCmd() }
func (m *PersonasPageModel) loadCmd() tea.Cmd {
	conn, scope, gen := m.Conn, m.scope(), m.Generation
	return func() tea.Msg {
		items, err := daemon.ListPersonas(context.Background(), conn, scope)
		return personasPageLoadedMsg{Items: items, Err: err, Gen: gen}
	}
}

func (m *PersonasPageModel) setItems(items []daemon.Persona) {
	m.Items = items
	rows := make([]listEntry, len(items))
	for i, item := range items {
		rows[i] = personaEntry(item)
	}
	m.setRows(rows)
}

func (m *PersonasPageModel) current() (daemon.Persona, bool) {
	row, ok := m.highlighted()
	if !ok {
		return daemon.Persona{}, false
	}
	i := slices.IndexFunc(m.Items, func(p daemon.Persona) bool { return personaKey(p) == row.key })
	if i < 0 {
		return daemon.Persona{}, false
	}
	return m.Items[i], true
}
func personaKey(p daemon.Persona) string { return p.Workspace + "\n" + p.ID }

func (m *PersonasPageModel) Update(msg tea.Msg) (PersonasPageModel, tea.Cmd) {
	switch msg := msg.(type) {
	case personasPageLoadedMsg:
		if !m.settle(msg.Gen, msg.Err, &m.Loading) {
			return *m, nil
		}
		m.Loaded = true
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
		if !m.Loading && !m.Opening && !m.Saving && m.Draft == nil && !m.confirm.Asking() {
			cmd := m.update(msg)
			return *m, cmd
		}
	}
	return *m, nil
}

func (m *PersonasPageModel) handleEditLoaded(msg personaEditLoadedMsg) (PersonasPageModel, tea.Cmd) {
	if msg.Gen != m.Generation || !m.Opening {
		return *m, nil
	}
	if msg.Err != nil {
		m.Opening, m.Error = false, msg.Err.Error()
		return *m, nil
	}
	if msg.Definition.ID != msg.ID || msg.Definition.Workspace != msg.Workspace {
		m.Opening = false
		m.Error = "The selected persona changed scope or was archived. Refresh the catalog before editing."
		return *m, nil
	}
	text, err := personaDocument(msg.Definition)
	if err != nil {
		m.Opening, m.Error = false, err.Error()
		return *m, nil
	}
	m.Draft = &personaDraft{Definition: msg.Definition, ETag: msg.ETag, Original: text, Text: text}
	return *m, m.editorCmd()
}

func (m *PersonasPageModel) handleEditorFinished(msg personaEditorFinishedMsg) (PersonasPageModel, tea.Cmd) {
	if msg.Gen != m.Generation || m.Draft == nil || !m.Opening {
		return *m, nil
	}
	m.Opening, m.Draft.Path, m.Draft.Readable = false, msg.Path, msg.Read
	if msg.Read {
		m.Draft.Text = msg.Text
	}
	if msg.Err != nil {
		m.Error = msg.Err.Error()
	} else if msg.Read && m.Draft.Text == m.Draft.Original {
		path := m.Draft.Path
		m.Draft, m.Notice = nil, "No changes made."
		return *m, discardPersonaDraftCmd(path)
	}
	return *m, nil
}

func (m *PersonasPageModel) handlePageSaved(msg personaPageSavedMsg) (PersonasPageModel, tea.Cmd) {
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
		m.Draft = nil
		m.Notice = fmt.Sprintf("Saved %s · revision %d. Existing sessions keep their pinned version.", msg.Definition.Name, msg.Definition.Revision)
	}
	// Read the catalog after success or refusal, without blessing a draft's old ETag.
	m.Loading, m.Generation = true, nextPageGeneration()
	return *m, m.loadCmd()
}

func (m *PersonasPageModel) key(msg tea.KeyPressMsg) (PersonasPageModel, tea.Cmd) {
	if m.Saving || m.Opening {
		// An editor or save already owns the operation. It cannot be cancelled by leaving.
		return *m, nil
	}
	if m.confirm.Asking() {
		return m.confirmKey(msg)
	}
	key := msg.String()
	if m.Draft != nil {
		return m.draftKey(key)
	}
	if key == "esc" || key == "ctrl+c" {
		gen := m.Generation
		return *m, func() tea.Msg { return PersonasPageDoneMsg{Gen: gen} }
	}
	if m.Loading {
		return *m, nil
	}
	return m.browseKey(msg)
}

func (m *PersonasPageModel) confirmKey(msg tea.KeyPressMsg) (PersonasPageModel, tea.Cmd) {
	if !m.confirm.Key(msg) {
		return *m, nil
	}
	path := m.Draft.Path
	m.Draft, m.Error = nil, ""
	m.confirm.Dismiss()
	return *m, discardPersonaDraftCmd(path)
}

func (m *PersonasPageModel) draftKey(key string) (PersonasPageModel, tea.Cmd) {
	switch key {
	case "ctrl+e":
		m.Opening, m.Error = true, ""
		return *m, m.editorCmd()
	case "enter":
		return m.saveDraft()
	case "esc", "ctrl+c":
		m.confirm.Ask("discard", "", "discard draft", "Discard this unsaved persona draft? The catalog stays unchanged.")
	}
	return *m, nil
}

func (m *PersonasPageModel) saveDraft() (PersonasPageModel, tea.Cmd) {
	if !m.Draft.Readable {
		m.Error = "The editor file could not be read. Reopen it before saving; the recovery file is retained."
		return *m, nil
	}
	if m.Loading {
		return *m, nil
	}
	if m.Draft.Text == m.Draft.Original {
		path := m.Draft.Path
		m.Draft, m.Error, m.Notice = nil, "", "No changes made."
		return *m, discardPersonaDraftCmd(path)
	}
	draft, err := parsePersonaDocument(m.Draft.Text, m.Draft.Definition.Workspace)
	if err != nil {
		m.Error = err.Error()
		return *m, nil
	}
	m.Saving, m.Error, m.Notice = true, "", ""
	conn, original, gen := m.Conn, *m.Draft, m.Generation
	return *m, func() tea.Msg {
		saved, _, err := daemon.SavePersona(context.Background(), conn, original.Definition.Workspace, original.Definition.ID, original.ETag, draft)
		if err == nil {
			removePersonaDraft(original.Path)
		}
		return personaPageSavedMsg{Definition: saved, Err: err, Gen: gen}
	}
}

func (m *PersonasPageModel) browseKey(msg tea.KeyPressMsg) (PersonasPageModel, tea.Cmd) {
	switch msg.String() {
	case "ctrl+r":
		m.Loading, m.Error, m.Notice, m.Generation = true, "", "", nextPageGeneration()
		return *m, m.loadCmd()
	case "ctrl+g":
		if m.Workspace == "" {
			return *m, nil
		}
		m.Global = !m.Global
		m.Loading, m.Loaded, m.Error, m.Notice, m.Generation = true, false, "", "", nextPageGeneration()
		m.setItems(nil)
		return *m, m.loadCmd()
	case "enter", "ctrl+e":
		return m.openSelectedPersona()
	}
	cmd := m.update(msg)
	return *m, cmd
}

func (m *PersonasPageModel) openSelectedPersona() (PersonasPageModel, tea.Cmd) {
	item, ok := m.current()
	if !ok {
		return *m, nil
	}
	m.Opening, m.Error, m.Notice, m.Generation = true, "", "", nextPageGeneration()
	conn, gen := m.Conn, m.Generation
	return *m, func() tea.Msg {
		definition, etag, err := daemon.GetPersona(context.Background(), conn, item.Workspace, item.ID)
		return personaEditLoadedMsg{ID: item.ID, Workspace: item.Workspace, Definition: definition, ETag: etag, Err: err, Gen: gen}
	}
}
