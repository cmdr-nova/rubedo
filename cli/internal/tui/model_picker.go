package tui

import (
	"context"
	"errors"
	"maps"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"

	"albedo/cli/internal/tui/chrome"

	"charm.land/bubbles/v2/textinput"
	tea "charm.land/bubbletea/v2"
)

// The /model picker lists every saved profile's models at once, grouped by
// profile, and lets each row carry a reasoning effort before you switch.

type ModelPickerSelectMsg struct {
	Model    string
	Provider string
	// Effort is inherit, default, or an explicit supported reasoning level.
	Effort      string
	CyberAccess string
	MakeDefault bool
}

// ModelPickerCapsMsg asks the app to save a change to a model's context. The
// cap and the compaction window belong to the model, for every session, so
// they save as soon as you make them rather than with a switch. Zero
// CompactAt clears the window.
type ModelPickerCapsMsg struct {
	Caps       daemon.ModelCapsRequest
	Generation int
}

// modelCapsSavedMsg answers a ModelPickerCapsMsg with the models settings'
// new ETag.
type modelCapsSavedMsg struct {
	Err        error
	ETag       string
	Generation int
}

type ModelPickerCancelMsg struct{}

type modelWindowLoadedMsg struct {
	err         error
	profile, id string
	model       daemon.Model
	generation  int
}

type modelCatalogLoadedMsg struct {
	Err        error
	Profile    string
	Models     []daemon.Model
	Generation int
}

// profileCatalog is one profile's models: the ones the session and the
// profile already use, then whatever the daemon lists.
type profileCatalog struct {
	name     string
	models   []daemon.Model
	settings config.Settings
	loading  bool
	failed   bool
}

// modelRow is a row you can pick: a profile's model, or the search text sent
// to a profile as a model id.
type modelRow struct {
	profile, cyberAccess string
	// hits are the byte offsets of the display name's matched characters.
	hits  []int
	model daemon.Model
	typed bool
}

func (r modelRow) key() string {
	if r.typed {
		return "typed\x00" + r.profile
	}
	return r.profile + "\x00" + r.model.ID + "\x00" + r.cyberAccess
}

type ModelPickerModel struct {
	readCtx          context.Context
	defaultSelection *ModelPickerSelectMsg
	cancelReads      context.CancelFunc
	Conn             *daemon.Connection
	efforts          map[string]string
	// saving is the cap change waiting on the daemon; keys wait with it.
	saving *daemon.ModelCapsRequest
	// The session's selection when the picker opened.
	Profile, Model, Effort string
	SessionID, CyberAccess string
	Error                  string
	confirm                chrome.Confirm
	rows                   []modelRow
	catalogs               []profileCatalog
	// edit is the window field in the details pane, live while editing.
	edit          textinput.Model
	search        textinput.Model
	Generation    int
	Width, Height int
	cursor        int
	editing       bool
	Saving        bool
	// browsing is set once you move through the list, so arrows change the
	// effort even while a search is typed.
	browsing bool
}

func NewModelPickerModel(conn *daemon.Connection, profiles config.Profiles, model, profile, effort string) ModelPickerModel {
	if profile == "" {
		profile = profiles.Active
	}
	names := slices.Sorted(maps.Keys(profiles.Providers))
	slices.SortStableFunc(names, func(a, b string) int {
		if a == b {
			return 0
		}
		if a == profile {
			return -1
		}
		if b == profile {
			return 1
		}
		return 0
	})

	catalogs := make([]profileCatalog, 0, len(names))
	for _, name := range names {
		settings := profiles.Providers[name]
		seeds := []string{settings.Model}
		if name == profile {
			seeds = []string{model, settings.Model}
		}
		catalogs = append(catalogs, profileCatalog{
			name:     name,
			settings: settings,
			loading:  true,
			models:   mergeModels(seeds, nil),
		})
	}

	search := newFilter("find a model or type a model ID")

	readCtx, cancelReads := context.WithCancel(context.Background())
	m := ModelPickerModel{
		Generation:  nextPageGeneration(),
		readCtx:     readCtx,
		cancelReads: cancelReads,
		Conn:        conn,
		Profile:     profile,
		Model:       model,
		Effort:      effort,
		catalogs:    catalogs,
		efforts:     map[string]string{},
		edit:        newWindowField(),
		search:      search,
	}
	m.refilter(true)
	current := modelRow{profile: profile, model: daemon.Model{ID: model}}.key()
	m.cursor = max(0, slices.IndexFunc(m.rows, func(r modelRow) bool { return r.key() == current }))
	return m
}

func (m *ModelPickerModel) SetSize(width, height int) {
	m.Width = width
	m.Height = height
	m.search.SetWidth(max(1, width-6))
}

func (m *ModelPickerModel) Close() {
	if m.cancelReads != nil {
		m.cancelReads()
	}
	m.Generation = nextPageGeneration()
}

func (m *ModelPickerModel) Init() tea.Cmd {
	cmds := []tea.Cmd{textinput.Blink}
	for _, c := range m.catalogs {
		cmds = append(cmds, m.listCmd(c))
	}
	return tea.Batch(cmds...)
}

func (m *ModelPickerModel) listCmd(c profileCatalog) tea.Cmd {
	conn, ctx, generation, sessionID := m.Conn, m.readCtx, m.Generation, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return modelCatalogLoadedMsg{Generation: generation, Profile: c.name, Err: errors.New("daemon connection unavailable")}
		}
		models, err := daemon.ListSessionProfileModels(ctx, conn, sessionID, c.name)
		if err != nil {
			return modelCatalogLoadedMsg{Generation: generation, Profile: c.name, Err: err}
		}
		for _, seed := range c.models {
			if slices.ContainsFunc(models, func(model daemon.Model) bool { return model.ID == seed.ID }) {
				continue
			}
			model, lookupErr := daemon.SessionProfileModel(ctx, conn, sessionID, c.name, seed.ID)
			if lookupErr == nil {
				models = append(models, model)
			}
		}
		return modelCatalogLoadedMsg{Generation: generation, Profile: c.name, Models: models}
	}
}

func utf16Length(s string) int {
	length := 0
	for _, char := range s {
		length++
		if char > 0xffff {
			length++
		}
	}
	return length
}

func validateModelID(m string) error {
	m = strings.TrimSpace(m)
	if m == "" || utf16Length(m) > 512 || strings.ContainsFunc(m, func(r rune) bool { return r < 0x20 || r == 0x7f }) {
		return errors.New("enter a model id of 1–512 characters")
	}
	return nil
}

func (m *ModelPickerModel) highlighted() (modelRow, bool) {
	if m.cursor < 0 || m.cursor >= len(m.rows) {
		return modelRow{}, false
	}
	return m.rows[m.cursor], true
}

func (m *ModelPickerModel) catalog(profile string) profileCatalog {
	if i := slices.IndexFunc(m.catalogs, func(c profileCatalog) bool { return c.name == profile }); i >= 0 {
		return m.catalogs[i]
	}
	return profileCatalog{}
}

// effort is the row's own pick, else the session's choice. A session level the
// row's model does not offer becomes medium when the model has it, otherwise
// the model default, so Enter never sends a level the daemon would refuse.
func (m *ModelPickerModel) effort(r modelRow) string {
	if choice, ok := m.efforts[r.key()]; ok {
		return choice
	}
	if m.unsupported(r, m.Effort) {
		if slices.Contains(r.model.Efforts, "medium") {
			return "medium"
		}
		return "default"
	}
	return m.Effort
}

// unsupported reports whether a listed model lacks the level choice resolves to.
func (m *ModelPickerModel) unsupported(r modelRow, choice string) bool {
	effective := reasoningEffort(choice, r.model.DefaultEffort, m.rowProfileEffort(r))
	usesAdapterDefault := r.model.DefaultEffortSource == "albedo" && (choice == "default" || choice == "inherit" && !profileEffort(m.rowProfileEffort(r)))
	return effective != "" && r.model.CapKey != "" && !slices.Contains(r.model.Efforts, effective) && !usesAdapterDefault
}

func (m *ModelPickerModel) defaultLevel(r modelRow) string {
	mode := "inherit"
	if m.effort(r) == "default" {
		mode = "default"
	}
	return reasoningEffort(mode, r.model.DefaultEffort, m.rowProfileEffort(r))
}

func (m *ModelPickerModel) effortLevelsFor(r modelRow) []string {
	return levelChoices(r.model.Efforts, m.defaultLevel(r))
}

func effortChoiceLabel(choice string) string {
	switch choice {
	case "inherit", "default":
		return nameCase("Default")
	case "":
		return nameCase("Previous setting")
	default:
		return reasoningName(choice)
	}
}

func reasoningName(level string) string {
	switch {
	case level == "":
		return nameCase("Provider default")
	case prefs.Names == namesIDs:
		return level
	case level == "xhigh":
		return nameCase("Extra high")
	}
	first, size := utf8.DecodeRuneInString(level)
	return nameCase(string(unicode.ToUpper(first)) + level[size:])
}

// only ids join the model and its level with a colon, names have spaces in them
func levelJoin() string {
	if prefs.Names == namesIDs {
		return ":"
	}
	return " · "
}

// words around names, like "Provider default", take the case the names do
func nameCase(text string) string {
	if prefs.Names == namesPretty {
		return text
	}
	return strings.ToLower(text)
}

func profileEffort(level string) bool { return level != "" && level != "inherit" && level != "default" }

func reasoningEffort(choice, modelDefault, profile string) string {
	switch choice {
	case "inherit":
		if profileEffort(profile) {
			return profile
		}
		return modelDefault
	case "default":
		return modelDefault
	default:
		return choice
	}
}

func reasoningValue(choice, modelDefault, profile string) string {
	if choice == "" {
		return "Previous setting"
	}
	return reasoningName(reasoningEffort(choice, modelDefault, profile))
}

func reasoningSource(choice, modelDefault, profile, name, source string) string {
	switch choice {
	case "":
		return "Previous setting; choose Default to follow current defaults"
	case "inherit":
		if profileEffort(profile) {
			return "From " + name + " profile"
		}
	case "default":
	default:
		return "Override for this session"
	}
	if source == "albedo" {
		return "Albedo fallback"
	}
	if modelDefault == "" {
		return "Chosen by the provider"
	}
	return "Model default"
}

func (m *ModelPickerModel) rowProfileEffort(r modelRow) string {
	if effort := m.catalog(r.profile).settings.Effort; effort != nil {
		return *effort
	}
	return ""
}

func (m *ModelPickerModel) effortDescription(r modelRow) string {
	return reasoningValue(m.effort(r), r.model.DefaultEffort, m.rowProfileEffort(r))
}

func (m *ModelPickerModel) effortSource(r modelRow) string {
	choice := m.effort(r)
	if m.unsupported(r, choice) {
		return "Unsupported by this model; choose Default or another level"
	}
	return strings.TrimPrefix(reasoningSource(choice, r.model.DefaultEffort, m.rowProfileEffort(r), r.profile, r.model.DefaultEffortSource), "From ")
}

func (m *ModelPickerModel) toggleEffortSource() bool {
	r, ok := m.highlighted()
	if !ok || !profileEffort(m.rowProfileEffort(r)) {
		return false
	}
	choice := "default"
	if m.effort(r) == "default" {
		choice = "inherit"
	}
	m.efforts[r.key()] = choice
	return true
}

// effortSteps are the levels that fill a square. None and off fill nothing.
func effortSteps(levels []string) []string {
	return slices.DeleteFunc(slices.Clone(levels), func(l string) bool { return l == "none" || l == "off" })
}

// stepEffort moves the highlighted row's effort one level, stopping at the
// ends. It reports whether the row has levels to step through.
func (m *ModelPickerModel) stepEffort(by int) bool {
	r, ok := m.highlighted()
	if !ok {
		return false
	}
	levels := m.effortLevelsFor(r)
	chosen := reasoningEffort(m.effort(r), r.model.DefaultEffort, m.rowProfileEffort(r))
	if chosen == "" {
		chosen = "inherit"
	}
	at := slices.Index(levels, chosen)
	next := levels[min(max(at+by, 0), len(levels)-1)]
	mode := "inherit"
	if m.effort(r) == "default" {
		mode = "default"
	}
	if next == "inherit" || next == m.defaultLevel(r) {
		next = mode
	}
	m.efforts[r.key()] = next
	return true
}

// raisable reports whether a model's provider offers a window past its default.
func raisable(model daemon.Model) bool {
	return model.MaxContext > model.Context && model.Context > 0
}

// Wait for the catalog before resolving unlisted IDs individually.
func (m *ModelPickerModel) compactable(r modelRow) bool {
	return r.model.CapKey != "" || (m.Conn != nil && !m.catalog(r.profile).loading)
}

func (m *ModelPickerModel) editWindow(r modelRow) (ModelPickerModel, tea.Cmd) {
	if r.model.CapKey == "" {
		ctx, conn, sessionID, generation := m.readCtx, m.Conn, m.SessionID, m.Generation
		return *m, func() tea.Msg {
			model, err := daemon.SessionProfileModel(ctx, conn, sessionID, r.profile, r.model.ID)
			return modelWindowLoadedMsg{model: model, err: err, profile: r.profile, id: r.model.ID, generation: generation}
		}
	}
	m.editing, m.Error = true, ""
	m.edit.SetValue(compactTokensOrEmpty(r.model.CompactAt))
	m.edit.CursorEnd()
	return *m, nil
}

// window is the context a row would switch with.
func (m *ModelPickerModel) window(r modelRow) int {
	if raisable(r.model) && r.model.Raised {
		return r.model.MaxContext
	}
	return r.model.Context
}

func (m *ModelPickerModel) move(by int) {
	if len(m.rows) > 0 {
		m.cursor = min(max(m.cursor+by, 0), len(m.rows)-1)
		m.browsing = true
	}
}

func (m *ModelPickerModel) Update(msg tea.Msg) (ModelPickerModel, tea.Cmd) {
	switch msg := msg.(type) {
	case modelWindowLoadedMsg:
		return m.handleWindowLoaded(msg)
	case modelCatalogLoadedMsg:
		return m.handleCatalogLoaded(msg)
	case modelCapsSavedMsg:
		return m.handleCapsSaved(msg)
	case tea.KeyPressMsg:
		if next, cmd, handled := m.handleKey(msg); handled {
			return next, cmd
		}
	}
	return m.updateSearch(msg)
}

func (m *ModelPickerModel) handleWindowLoaded(msg modelWindowLoadedMsg) (ModelPickerModel, tea.Cmd) {
	r, ok := m.highlighted()
	if msg.generation != m.Generation || !ok || msg.profile != r.profile || msg.id != r.model.ID || r.model.CapKey != "" || m.confirm.Asking() {
		return *m, nil
	}
	if msg.err != nil {
		m.Error = msg.err.Error()
		return *m, nil
	}
	i := slices.IndexFunc(m.catalogs, func(c profileCatalog) bool { return c.name == r.profile })
	m.catalogs = slices.Clone(m.catalogs)
	c := &m.catalogs[i]
	c.models = slices.DeleteFunc(slices.Clone(c.models), func(model daemon.Model) bool { return model.ID == msg.id })
	c.models = append(c.models, msg.model)
	r.typed, r.model = false, msg.model
	m.refilter(false)
	m.cursor = max(0, slices.IndexFunc(m.rows, func(row modelRow) bool { return row.key() == r.key() }))
	return m.editWindow(r)
}

func (m *ModelPickerModel) handleCatalogLoaded(msg modelCatalogLoadedMsg) (ModelPickerModel, tea.Cmd) {
	if msg.Generation != m.Generation {
		return *m, nil
	}
	i := slices.IndexFunc(m.catalogs, func(c profileCatalog) bool { return c.name == msg.Profile })
	if i < 0 {
		return *m, nil
	}
	m.catalogs = slices.Clone(m.catalogs)
	c := &m.catalogs[i]
	c.loading, c.failed = false, msg.Err != nil
	seeds := make([]string, len(c.models))
	for j, model := range c.models {
		seeds[j] = model.ID
	}
	listed := msg.Models
	if msg.Err != nil {
		listed = nil
	}
	c.models = mergeModels(seeds, listed)
	m.refilter(false)
	return *m, nil
}

func (m *ModelPickerModel) handleCapsSaved(msg modelCapsSavedMsg) (ModelPickerModel, tea.Cmd) {
	if msg.Generation != m.Generation || m.saving == nil {
		return *m, nil
	}
	saved := *m.saving
	m.saving = nil
	if msg.Err != nil {
		m.Error = chrome.OperationError(msg.Err, "Model settings error: ", "Model settings may have changed. Check them before trying again.")
		return *m, nil
	}
	m.applyCaps(saved)
	return *m, nil
}

func (m *ModelPickerModel) handleKey(msg tea.KeyPressMsg) (ModelPickerModel, tea.Cmd, bool) {
	if m.Saving || m.saving != nil {
		return *m, nil, true
	}
	if m.editing {
		next, cmd := m.updateEdit(msg)
		return next, cmd, true
	}
	if m.confirm.Asking() {
		next, cmd := m.handleConfirmKey(msg)
		return next, cmd, true
	}
	return m.handleBrowseKey(msg)
}

func (m *ModelPickerModel) handleBrowseKey(msg tea.KeyPressMsg) (ModelPickerModel, tea.Cmd, bool) {
	key := msg.String()
	switch key {
	case "esc", "ctrl+c", "ctrl+d":
		return *m, func() tea.Msg { return ModelPickerCancelMsg{} }, true
	case "enter":
		next, cmd := m.selectHighlighted(false)
		return next, cmd, true
	case "ctrl+s":
		next, cmd := m.selectHighlighted(true)
		return next, cmd, true
	case "up", "ctrl+p", "down", "ctrl+n", "pgup", "pgdown":
		m.move(map[string]int{"up": -1, "ctrl+p": -1, "down": 1, "ctrl+n": 1, "pgup": -max(1, m.Height/2), "pgdown": max(1, m.Height/2)}[key])
		return *m, nil, true
	case "tab":
		return m.toggleCapRaise()
	case "ctrl+e":
		return m.startEditWindow()
	case "ctrl+x", "ctrl+t", "left", "right":
		if m.handleEffortKey(key) {
			return *m, nil, true
		}
	}
	return *m, nil, false
}

func (m *ModelPickerModel) toggleCapRaise() (ModelPickerModel, tea.Cmd, bool) {
	r, ok := m.highlighted()
	if !ok || !raisable(r.model) {
		return *m, nil, false
	}
	next, cmd := m.saveCaps(daemon.ModelCapsRequest{CapKey: r.model.CapKey, Raise: new(!r.model.Raised)})
	return next, cmd, true
}

func (m *ModelPickerModel) startEditWindow() (ModelPickerModel, tea.Cmd, bool) {
	r, ok := m.highlighted()
	if !ok || !m.compactable(r) {
		return *m, nil, false
	}
	next, cmd := m.editWindow(r)
	return next, cmd, true
}

func (m *ModelPickerModel) handleEffortKey(key string) bool {
	switch key {
	case "ctrl+x":
		if r, ok := m.highlighted(); ok {
			m.efforts[r.key()] = "inherit"
			return true
		}
	case "ctrl+t":
		return m.toggleEffortSource()
	case "left", "right":
		// Arrows edit a typed search until you move into the list.
		by := map[string]int{"left": -1, "right": 1}[key]
		return (m.search.Value() == "" || m.browsing) && m.stepEffort(by)
	}
	return false
}

func (m *ModelPickerModel) handleConfirmKey(msg tea.KeyPressMsg) (ModelPickerModel, tea.Cmd) {
	if m.confirm.Key(msg) {
		choice := *m.defaultSelection
		m.confirm.Dismiss()
		m.defaultSelection = nil
		return *m, func() tea.Msg { return choice }
	}
	if !m.confirm.Asking() {
		m.defaultSelection = nil
	}
	return *m, nil
}

func (m *ModelPickerModel) selectHighlighted(makeDefault bool) (ModelPickerModel, tea.Cmd) {
	r, ok := m.highlighted()
	if !ok {
		return *m, nil
	}
	if err := validateModelID(r.model.ID); err != nil {
		m.Error = err.Error()
		return *m, nil
	}
	choice := ModelPickerSelectMsg{Model: r.model.ID, Provider: r.profile, Effort: m.effort(r), CyberAccess: r.cyberAccess, MakeDefault: makeDefault}
	if !makeDefault {
		m.Error = ""
		return *m, func() tea.Msg { return choice }
	}
	m.defaultSelection = &choice
	m.confirm.Ask("profile-default", r.profile, "save", "Apply here and save "+r.model.ID+" / "+effortChoiceLabel(choice.Effort)+" as defaults for profile "+r.profile+"? Reasoning changes also affect sessions following this profile.")
	return *m, nil
}

func (m *ModelPickerModel) updateSearch(msg tea.Msg) (ModelPickerModel, tea.Cmd) {
	before := m.search.Value()
	var cmd tea.Cmd
	m.search, cmd = m.search.Update(msg)
	if m.search.Value() != before {
		m.browsing = false
		m.Error = ""
		m.refilter(true)
	}
	return *m, cmd
}

// updateEdit is the window field's keys: enter saves the value, esc drops it.
func (m *ModelPickerModel) updateEdit(msg tea.KeyPressMsg) (ModelPickerModel, tea.Cmd) {
	r, ok := m.highlighted()
	switch msg.String() {
	case "esc", "ctrl+c":
		m.editing, m.Error = false, ""
	case "enter":
		if !ok {
			break
		}
		tokens, err := m.parseWindow(r)
		if err != nil {
			m.Error = err.Error()
			break
		}
		m.editing = false
		if tokens != r.model.CompactAt {
			return m.saveCaps(daemon.ModelCapsRequest{CapKey: r.model.CapKey, CompactAt: &tokens})
		}
	default:
		var cmd tea.Cmd
		m.edit, cmd = m.edit.Update(msg)
		m.Error = ""
		return *m, cmd
	}
	return *m, nil
}

// parseWindow reads the field's text as the row's compaction window. An empty
// field clears it. It fails, saying why, when the text is no window the model
// can compact below.
func (m *ModelPickerModel) parseWindow(r modelRow) (int, error) {
	raw := strings.TrimSpace(m.edit.Value())
	if raw == "" {
		return 0, nil
	}
	tokens, err := daemon.ParseTokenWindow(raw)
	if err != nil {
		return 0, err
	}
	if limit := m.window(r); limit > 0 && int(tokens) > limit {
		return 0, errors.New("past the model's " + compactTokens(limit) + " window")
	}
	return int(tokens), nil
}

// saveCaps hands the app a cap change to save now. The keys wait for its answer.
func (m *ModelPickerModel) saveCaps(caps daemon.ModelCapsRequest) (ModelPickerModel, tea.Cmd) {
	m.saving, m.Error = &caps, ""
	ask := ModelPickerCapsMsg{Generation: m.Generation, Caps: caps}
	return *m, func() tea.Msg { return ask }
}

// applyCaps shows a saved change on every row of the model, whichever profile
// lists it: the cap belongs to the model.
func (m *ModelPickerModel) applyCaps(caps daemon.ModelCapsRequest) {
	m.catalogs = slices.Clone(m.catalogs)
	for i := range m.catalogs {
		c := &m.catalogs[i]
		c.models = slices.Clone(c.models)
		for j := range c.models {
			if c.models[j].CapKey != caps.CapKey {
				continue
			}
			if caps.Raise != nil {
				c.models[j].Raised = *caps.Raise
			}
			if caps.CompactAt != nil {
				c.models[j].CompactAt = *caps.CompactAt
			}
		}
	}
	m.refilter(false)
}

// ── view ───────────────────────────────────────────────────────────────────

// The row prefix is the selection bar and a space.
const modelRowPrefix = 2

func modelLabel(model daemon.Model) string {
	if label := strings.TrimSpace(model.Label); label != "" && prefs.Names != namesIDs {
		return nameCase(label)
	}
	return model.ID
}
