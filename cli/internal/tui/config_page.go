package tui

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/tui/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// ConfigPageModel is the /config screen: the declared settings under their
// category's heading, one section for the daemon's own settings and one per
// installed extension that declares some, one row per declared field, and
// what each field is saved to or defaults to at the row's edge. A map field
// lists its entries under it and a choices field its rows. enter or ctrl+e
// edits the highlighted field or map entry, ctrl+d deletes an entry, left and
// right pick a choice and save it, ctrl+x drops a field's saved value so the
// default applies again, and every save carries the group validator last
// read.
type ConfigPageModel struct {
	pageStatus
	listView

	serviceScreen        tea.Msg
	UI                   daemon.UIPreferences
	Conn                 *daemon.Connection
	Form                 *configForm
	destination          settingsDestination
	paneOwner, paneLabel string
	// Sections are the group as the daemon last reported it, and the
	// terminal's own section, in category order; ETag is the validator the
	// next daemon save has to match.
	Sections []daemon.ExtensionSettingsSection
	ETag     string
	places   map[string]configPlace
	confirm  chrome.Confirm
	// noticeWarns says the notice is a warning rather than a save that went through.
	hasAccount, noticeWarns bool
}

// configPlace is what a row stands for: a declared field, or under a map or
// choices field one of its entries, or the row that adds a map entry. unset
// is what a choices row means while nothing is picked.
type configPlace struct {
	entry   string
	unset   string
	setting daemon.ExtensionSetting
	section daemon.ExtensionSettingsSection
	add     bool
}

// field reports a row that stands for the whole declared field.
func (p configPlace) field() bool { return p.entry == "" && !p.add }

func (p configPlace) resettable() bool {
	return p.setting.Kind != daemon.SettingInfo && p.field() && p.setting.Saved.Set()
}

// inline reports a map or choices field, which lists its entries as rows.
func (p configPlace) inline() bool {
	return p.setting.Kind == daemon.SettingMap || p.setting.Kind == daemon.SettingChoices
}

func (p configPlace) key() string {
	if p.field() {
		return configRowKey(p.section.Name, p.setting.Key)
	}
	return configEntryKey(p.section.Name, p.setting.Key, p.entry)
}

type configLoadedMsg struct {
	UI       daemon.UIPreferences
	Err      error
	Settings daemon.ExtensionSettings
	Gen      int
}

type configSavedMsg struct {
	UI       *daemon.UIPreferences
	Err      error
	Prefs    *terminalPrefs
	Settings daemon.ExtensionSettings
	Gen      int
}

type ConfigPageDoneMsg struct{}

type ChatOpenConfigPageMsg struct{}

// The row a declared field draws as, and the one a declared section with no
// fields draws as, so its problem is visible without enter.
const (
	chatDisplaySection = "/settings/ui"
	configNoFields     = "no settings"
	configTagWidth     = 24
	configAddEntry     = "add an entry"
)

// configCategories are the headings /config groups sections under, in the
// order it shows them.
var configCategories = []struct {
	category daemon.SettingCategory
	label    string
}{
	{daemon.SettingWebSearch, "web search"},
	{daemon.SettingContext, "context"},
	{daemon.SettingAgents, "agents"},
	{daemon.SettingModelsAndCaching, "models & caching"},
	{daemon.SettingTools, "tools"},
	{"chat_display", "chat"},
	{configTerminal, "terminal"},
}

// configCategory is where category stands among the headings, and its label.
func configCategory(category daemon.SettingCategory) (int, string) {
	for i, c := range configCategories {
		if c.category == category {
			return i, c.label
		}
	}
	return len(configCategories), string(category)
}

func NewConfigPageModel(conn *daemon.Connection) ConfigPageModel {
	return ConfigPageModel{
		Conn:       conn,
		pageStatus: newPageStatus(true),
		listView:   newListView("find a setting"),
	}
}

func (m *ConfigPageModel) SetSize(width, height int) {
	m.pageStatus.SetSize(width, height)
	m.setSize(width, height)
}

func (m *ConfigPageModel) Init() tea.Cmd { return m.loadCmd(m.Generation) }

func (m *ConfigPageModel) loadCmd(gen int) tea.Cmd {
	conn := m.Conn
	return func() tea.Msg {
		if conn == nil {
			return configLoadedMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}
		settings, err := daemon.GetExtensionSettings(context.Background(), conn)
		if err != nil {
			return configLoadedMsg{Err: err, Gen: gen}
		}
		ui, err := daemon.GetUI(context.Background(), conn)
		return configLoadedMsg{UI: ui, Settings: settings, Err: err, Gen: gen}
	}
}

func (m *ConfigPageModel) Update(msg tea.Msg) (ConfigPageModel, tea.Cmd) {
	switch msg := msg.(type) {
	case configLoadedMsg:
		return m.handleLoaded(msg)
	case configSavedMsg:
		return m.handleSaved(msg)
	case tea.PasteMsg:
		return m.handlePaste(msg)
	case tea.KeyPressMsg:
		return m.handleKeyPress(msg)
	}
	return *m, m.update(msg)
}

func (m *ConfigPageModel) handleLoaded(msg configLoadedMsg) (ConfigPageModel, tea.Cmd) {
	if !m.settle(msg.Gen, msg.Err, &m.Loading) {
		return *m, nil
	}
	m.Error = ""
	m.UI = msg.UI
	m.adopt(msg.Settings, "")
	return *m, nil
}

func (m *ConfigPageModel) handleSaved(msg configSavedMsg) (ConfigPageModel, tea.Cmd) {
	if msg.Gen != m.Generation {
		return *m, nil
	}
	m.Saving = false
	if msg.Err != nil {
		return m.handleSaveError(msg.Err)
	}
	if msg.UI != nil {
		m.UI = *msg.UI
	}
	if msg.Prefs != nil {
		prefs = *msg.Prefs
	}
	follow := ""
	if m.Form != nil && m.Form.Setting.Kind == daemon.SettingMap {
		follow = configEntryKey(m.Form.Section, m.Form.Setting.Key, m.Form.form.value(configFieldName))
	}
	m.adopt(msg.Settings, follow)
	m.Form, m.Error = nil, ""
	m.Notice, m.noticeWarns = "Saved.", false
	return *m, nil
}

func (m *ConfigPageModel) handleSaveError(err error) (ConfigPageModel, tea.Cmd) {
	if refusedConfiguration(err) {
		m.Error = ""
		m.Notice, m.noticeWarns = "These settings changed elsewhere. Review them before saving again.", true
		m.Loading, m.Generation = true, nextPageGeneration()
		return *m, m.loadCmd(m.Generation)
	}
	// The daemon refused the value: the form stays open with it.
	m.Error = err.Error()
	return *m, nil
}

func (m *ConfigPageModel) handlePaste(msg tea.PasteMsg) (ConfigPageModel, tea.Cmd) {
	if m.Form == nil || m.Saving {
		return *m, nil
	}
	before := m.Form.value()
	_, cmd := m.Form.update(msg)
	if m.Form.value() != before {
		m.Error = m.Form.problem()
	}
	return *m, cmd
}

func (m *ConfigPageModel) handleKeyPress(msg tea.KeyPressMsg) (ConfigPageModel, tea.Cmd) {
	switch {
	case m.Form != nil:
		return m.formKey(msg)
	case m.confirm.Asking():
		return m.confirmKey(msg)
	case msg.String() == "esc" || msg.String() == "ctrl+c":
		return *m, func() tea.Msg { return ConfigPageDoneMsg{} }
	case m.Loading || m.Saving:
		return *m, nil
	}
	return m.listKey(msg)
}

// formKey routes keys to the open form; esc closes it without saving. A value
// the form can already tell is wrong is refused here, and the daemon's own
// refusal keeps the form open with its detail in the footer.
func (m *ConfigPageModel) formKey(msg tea.KeyPressMsg) (ConfigPageModel, tea.Cmd) {
	if m.Saving {
		return *m, nil
	}
	if msg.String() == "esc" {
		m.Form, m.Error = nil, ""
		return *m, nil
	}
	before := m.Form.value()
	submit, cmd := m.Form.update(msg)
	if m.Form.value() != before {
		m.Error = m.Form.problem()
	}
	if !submit {
		return *m, cmd
	}
	value, err := m.Form.encoded()
	if err != nil {
		m.Error = err.Error()
		return *m, nil
	}
	return m.save(m.Form.Section, m.Form.Setting.Key, value)
}

// listKey acts on the highlighted row, or hands the key to the filter.
func (m *ConfigPageModel) listKey(msg tea.KeyPressMsg) (ConfigPageModel, tea.Cmd) {
	place, ok := m.current()
	switch key := msg.String(); key {
	case "enter", "ctrl+e":
		return m.openSelected(place, ok)
	case "ctrl+x":
		if ok && place.resettable() {
			return m.save(place.section.Name, place.setting.Key, nil)
		}
	case "left", "right":
		return m.horizontalKey(key, place, ok, msg)
	case "ctrl+d":
		if ok && place.setting.Kind == daemon.SettingMap && place.entry != "" {
			m.Error = ""
			m.confirm.Ask("delete", place.entry, "delete", fmt.Sprintf("Delete %s from %s?", place.entry, place.setting.Label))
		}
	case "ctrl+r":
		m.Error, m.Notice, m.Loading = "", "", true
		m.Generation = nextPageGeneration()
		return *m, m.loadCmd(m.Generation)
	default:
		return *m, m.update(msg)
	}
	return *m, nil
}

func (m *ConfigPageModel) openSelected(place configPlace, ok bool) (ConfigPageModel, tea.Cmd) {
	kind := place.setting.Kind
	if ok && kind == daemon.SettingBoolean {
		return m.toggleBoolean(place)
	}
	if row, selected := m.highlighted(); selected {
		switch row.key {
		case "account":
			owner := m.paneOwner
			return *m, func() tea.Msg { return openToolAccountMsg{owner} }
		case "service":
			screen := m.serviceScreen
			return *m, func() tea.Msg { return screen }
		}
	}
	if ok && kind != daemon.SettingInfo && (!place.inline() || kind == daemon.SettingMap && !place.field()) {
		m.Error, m.Notice = "", ""
		m.Form = newConfigForm(place)
	}
	return *m, nil
}

func (m *ConfigPageModel) horizontalKey(key string, place configPlace, ok bool, msg tea.KeyPressMsg) (ConfigPageModel, tea.Cmd) {
	if ok && place.setting.Kind == daemon.SettingBoolean {
		return m.toggleBoolean(place)
	}
	if ok && place.setting.Kind == daemon.SettingChoices && place.entry != "" {
		return m.pick(place, map[string]int{"left": -1, "right": 1}[key])
	}
	return *m, m.update(msg)
}

// confirmKey deletes the map entry the question asked about on enter.
func (m *ConfigPageModel) confirmKey(msg tea.KeyPressMsg) (ConfigPageModel, tea.Cmd) {
	if !m.confirm.Key(msg) {
		return *m, nil
	}
	entry := m.confirm.Target
	m.confirm.Dismiss()
	place, ok := m.current()
	if !ok || place.entry != entry {
		return *m, nil
	}
	entries := maps.Clone(place.setting.Saved.Map)
	delete(entries, entry)
	return m.save(place.section.Name, place.setting.Key, configObject(entries))
}

// toggleBoolean saves the opposite of the current effective value. An unset
// setting uses its declared default, or false when it has none.
func (m *ConfigPageModel) toggleBoolean(place configPlace) (ConfigPageModel, tea.Cmd) {
	value := json.RawMessage("false")
	if nextBooleanValue(place.setting) {
		value = json.RawMessage("true")
	}
	return m.save(place.section.Name, place.setting.Key, value)
}

func nextBooleanValue(setting daemon.ExtensionSetting) bool {
	current := setting.Default.Boolean
	if setting.Saved.Boolean != nil {
		current = setting.Saved.Boolean
	}
	return current == nil || !*current
}

// pick steps a choices row through unset, the fixed options and the names in
// the map the options come from, wrapping around, and saves the whole field.
func (m *ConfigPageModel) pick(place configPlace, by int) (ConfigPageModel, tea.Cmd) {
	options := configOptions(place)
	picks := maps.Clone(place.setting.Saved.Map)
	if picks == nil {
		picks = map[string]string{}
	}
	next := options[(max(0, slices.Index(options, picks[place.entry]))+by+len(options))%len(options)]
	if picks[place.entry] = next; next == "" {
		delete(picks, place.entry)
	}
	return m.save(place.section.Name, place.setting.Key, configObject(picks))
}

// configOptions are what a choices row cycles through, unset first.
func configOptions(place configPlace) []string {
	options := append([]string{""}, place.setting.Options...)
	if i := slices.IndexFunc(place.section.Fields, func(field daemon.ExtensionSetting) bool { return field.Key == place.setting.OptionsFrom }); i >= 0 {
		options = append(options, slices.Sorted(maps.Keys(place.section.Fields[i].Saved.Map))...)
	}
	return options
}

// save sends one value under the observed group validator; a nil value is
// JSON null, which drops the saved value so the default applies. The
// terminal's own section is written to its file instead.
func (m *ConfigPageModel) save(section, key string, value json.RawMessage) (ConfigPageModel, tea.Cmd) {
	m.Saving, m.Error = true, ""
	m.Generation = nextPageGeneration()
	conn, gen, etag, uiETag := m.Conn, m.Generation, m.ETag, m.UI.ETag
	if section == prefsFile || section == chatDisplaySection {
		sections := slices.DeleteFunc(slices.Clone(m.Sections), func(s daemon.ExtensionSettingsSection) bool {
			return s.Name == prefsFile || s.Name == chatDisplaySection
		})
		return *m, func() tea.Msg {
			if section == chatDisplaySection {
				var name string
				if len(value) > 0 {
					if err := json.Unmarshal(value, &name); err != nil {
						return configSavedMsg{Err: err, Gen: gen}
					}
				}
				name = strings.TrimSpace(name)
				saved, err := daemon.PatchUI(context.Background(), conn, daemon.UIPreferencesPatch{AssistantName: &name, ETag: uiETag})
				return configSavedMsg{Settings: daemon.ExtensionSettings{Sections: sections, ETag: etag}, UI: &saved, Err: err, Gen: gen}
			}
			saved, err := saveTerminalPref(key, value)
			return configSavedMsg{Settings: daemon.ExtensionSettings{Sections: sections, ETag: etag}, Prefs: &saved, Err: err, Gen: gen}
		}
	}
	return *m, func() tea.Msg {
		settings, err := daemon.SaveExtensionSetting(context.Background(), conn, etag, section, key, value)
		return configSavedMsg{Settings: settings, Err: err, Gen: gen}
	}
}

// adopt replaces the group and rebuilds the rows, which keeps the cursor on
// the same row, on follow when given, or where it was when its row is gone.
// Sections keep the daemon's order within their category.
func (m *ConfigPageModel) adopt(settings daemon.ExtensionSettings, follow string) {
	m.Sections, m.ETag = append(slices.Clone(settings.Sections), m.chatDisplaySection(), terminalSection()), settings.ETag
	slices.SortStableFunc(m.Sections, func(a, b daemon.ExtensionSettingsSection) int {
		ai, _ := configCategory(a.Category)
		bi, _ := configCategory(b.Category)
		return cmp.Compare(ai, bi)
	})
	keep, at := follow, m.Cursor
	if row, ok := m.highlighted(); ok && keep == "" {
		keep = row.key
	}
	rows := m.paneLeadingRows()
	m.places = map[string]configPlace{}
	for _, section := range m.Sections {
		if !m.includesSection(section) {
			continue
		}
		rows = m.appendSectionRows(rows, section)
	}
	m.rows = rows
	m.refilter(keep)
	if _, kept := m.places[keep]; !kept {
		m.move(at)
	}
}

func (m *ConfigPageModel) chatDisplaySection() daemon.ExtensionSettingsSection {
	var name daemon.SettingValue
	if m.UI.AssistantName != "" {
		name.Text = &m.UI.AssistantName
	}
	return daemon.ExtensionSettingsSection{
		Name:     chatDisplaySection,
		Category: "chat_display",
		Label:    "display",
		Fields: []daemon.ExtensionSetting{{
			Key:         "assistant_name",
			Label:       "assistant name",
			Description: "Sender label shared by all chats. Press ctrl+x to restore albedo.",
			Kind:        daemon.SettingText,
			Saved:       name,
		}},
	}
}

func (m *ConfigPageModel) paneLeadingRows() []listEntry {
	var rows []listEntry
	if m.hasAccount {
		rows = append(rows, listEntry{key: "account", name: "account", tag: "›", search: []string{"sign in", "sign out"}})
	}
	if m.serviceScreen != nil {
		rows = append(rows, listEntry{key: "service", name: "manage " + m.paneLabel, tag: "›"})
	}
	return rows
}

func configSectionDestination(sectionName string) settingsDestination {
	switch sectionName {
	case prefsFile:
		return terminalDisplay
	case chatDisplaySection:
		return chatDisplay
	default:
		return extensionFields
	}
}

func (m *ConfigPageModel) includesSection(section daemon.ExtensionSettingsSection) bool {
	if m.paneOwner != "" && section.Name != m.paneOwner {
		return false
	}
	if m.destination != "" && m.destination != configSectionDestination(section.Name) {
		return false
	}
	return len(section.Fields) > 0 || m.paneOwner == "" || section.Problem != ""
}

func (m *ConfigPageModel) appendSectionRows(rows []listEntry, section daemon.ExtensionSettingsSection) []listEntry {
	if len(section.Fields) == 0 {
		return append(rows, m.sectionEntry(section))
	}
	for _, setting := range section.Fields {
		for _, place := range configPlaces(section, setting) {
			m.places[place.key()] = place
			rows = append(rows, m.placeEntry(place))
		}
	}
	return rows
}

// current is the row under the cursor.
func (m *ConfigPageModel) current() (configPlace, bool) {
	row, _ := m.highlighted()
	place, ok := m.places[row.key]
	return place, ok
}

func configRowKey(section, key string) string { return section + "/" + key }

func configEntryKey(section, key, entry string) string {
	return configRowKey(section, key) + "\n" + entry
}

// configPlaces are a declared field's rows: the field, then a map's entries
// by name and the row that adds one, or a choices field's declared rows and
// any saved row it no longer declares.
func configPlaces(section daemon.ExtensionSettingsSection, setting daemon.ExtensionSetting) []configPlace {
	places := []configPlace{{section: section, setting: setting}}
	saved := slices.Sorted(maps.Keys(setting.Saved.Map))
	switch setting.Kind {
	case daemon.SettingMap:
		for _, name := range saved {
			places = append(places, configPlace{section: section, setting: setting, entry: name})
		}
		places = append(places, configPlace{section: section, setting: setting, add: true})
	case daemon.SettingChoices:
		rows := slices.Clone(setting.Rows)
		for _, name := range saved {
			if !slices.ContainsFunc(rows, func(row protocol.DeclaredSettingRow) bool { return row.Name == name }) {
				rows = append(rows, protocol.DeclaredSettingRow{Name: name, Unset: "unset"})
			}
		}
		for _, row := range rows {
			places = append(places, configPlace{section: section, setting: setting, entry: row.Name, unset: row.Unset})
		}
	case daemon.SettingBoolean, daemon.SettingInteger, daemon.SettingText, daemon.SettingLimit, daemon.SettingInfo:
	}
	return places
}

// placeEntry is one row: a field with what it is saved to or defaults to at
// the edge, a map entry with its value, or a choices row with its pick, or
// what unset means in muted style, between arrows while highlighted.
func (m *ConfigPageModel) placeEntry(place configPlace) listEntry {
	section, setting := place.section, place.setting
	_, category := configCategory(section.Category)
	entry := m.sectionProblem(listEntry{
		key:     place.key(),
		group:   category,
		section: section.Label,
		name:    setting.Label,
		search:  []string{setting.Key, section.Name, section.Label, category, setting.Description},
	}, section)
	if m.paneOwner != "" {
		entry.section, entry.group = "", ""
	}
	entry.detail = func(width int) []string { return m.settingDetails(section, setting, width) }
	if !place.field() {
		entry.parent = configRowKey(section.Name, setting.Key)
		entry.detail = func(width int) []string { return m.entryDetails(place, width) }
	}
	switch {
	case place.add:
		entry.name = "  + " + configAddEntry
	case setting.Kind == daemon.SettingMap && place.entry != "":
		entry.name = "  " + place.entry
		entry.tag = chrome.DefaultStyles.Bold.Render(ansi.Truncate(setting.Saved.Map[place.entry], configTagWidth, "…"))
	case place.entry != "":
		style, pick := chrome.DefaultStyles.Bold, setting.Saved.Map[place.entry]
		if pick == "" {
			style, pick = chrome.DefaultStyles.Muted, place.unset
		}
		entry.name = "  " + place.entry
		entry.tag, entry.selTag = style.Render(pick), style.Render("‹ "+pick+" ›")
	case !place.inline():
		entry.tag = configTag(setting)
	}
	return entry
}

// sectionEntry stands in for a declared section that has no fields, so a
// problem it reports is still seen without enter.
func (m *ConfigPageModel) sectionEntry(section daemon.ExtensionSettingsSection) listEntry {
	_, category := configCategory(section.Category)
	entry := m.sectionProblem(listEntry{
		key:     configRowKey(section.Name, ""),
		group:   category,
		section: section.Label,
		name:    configNoFields,
		search:  []string{section.Name, section.Label, category, section.Description},
	}, section)
	entry.detail = func(width int) []string { return m.sectionDetails(section, width) }
	return entry
}

// sectionProblem puts what the section's owner says about its saved section on
// every row of that section.
func (m *ConfigPageModel) sectionProblem(entry listEntry, section daemon.ExtensionSettingsSection) listEntry {
	if section.Problem != "" {
		entry.lead = chrome.DefaultStyles.Warning.Render("problem")
		entry.desc = section.Problem
	}
	return entry
}

// configTag is what a row shows at its edge: the saved value in bold, or the
// default in muted style, the colour alone saying it is only the default.
func configTag(setting daemon.ExtensionSetting) string {
	if setting.Saved.Set() {
		return chrome.DefaultStyles.Bold.Render(ansi.Truncate(configValue(setting, setting.Saved), configTagWidth, "…"))
	}
	return chrome.DefaultStyles.Muted.Render(ansi.Truncate(configDefault(setting), configTagWidth, "…"))
}

// settingDetails is the pane: what the setting is, what it takes, and what it
// holds now.
func (m *ConfigPageModel) settingDetails(section daemon.ExtensionSettingsSection, setting daemon.ExtensionSetting, width int) []string {
	lines := paneTitle(setting.Label, setting.Description, width)
	if setting.Kind == daemon.SettingInfo {
		return append(lines, factRows("value", setting.Saved.String(), width)...)
	}
	if section.Problem != "" {
		lines = append(lines, factRows("problem", section.Problem, width)...)
	}
	lines = append(lines, factRows("section", section.Name, width)...)
	lines = append(lines, factRows("key", setting.Key, width)...)
	lines = append(lines, factRows("range", configRule(setting), width)...)
	lines = append(lines, factRows("default", configDefault(setting), width)...)
	return append(lines, factRows("saved", configSaved(setting), width)...)
}

// entryDetails is the pane for a map entry, the row that adds one, or a
// choices row: what it belongs to, and what it holds or picks.
func (m *ConfigPageModel) entryDetails(place configPlace, width int) []string {
	title, value := place.entry, place.setting.Saved.Map[place.entry]
	if place.add {
		title = configAddEntry
	}
	lines := paneTitle(title, place.setting.Description, width)
	lines = append(lines, factRows("field", place.setting.Label, width)...)
	switch {
	case place.add:
		return lines
	case place.setting.Kind == daemon.SettingMap:
		return append(lines, factRows("value", value, width)...)
	case value == "":
		value = "unset"
	}
	lines = append(lines, factRows("pick", value, width)...)
	lines = append(lines, factRows("if unset", place.unset, width)...)
	return append(lines, factRows("options", strings.Join(configOptions(place)[1:], ", "), width)...)
}

func (m *ConfigPageModel) sectionDetails(section daemon.ExtensionSettingsSection, width int) []string {
	lines := paneTitle(section.Label, section.Description, width)
	if section.Problem != "" {
		lines = append(lines, factRows("problem", section.Problem, width)...)
	}
	lines = append(lines, factRows("section", section.Name, width)...)
	return append(lines, paneNote("This section has no settings.", width)...)
}

// hints are the keys this screen answers now for the highlighted row.
func (m *ConfigPageModel) hints(place configPlace, ok bool) []chrome.Hint {
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}}
	hints = append(hints, m.placeActionHints(place, ok)...)
	if ok && place.resettable() {
		hints = append(hints, chrome.Hint{Key: "ctrl+x", Does: "reset"})
	}
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
}

func (m *ConfigPageModel) placeActionHints(place configPlace, ok bool) []chrome.Hint {
	if !ok {
		if row, selected := m.highlighted(); selected && (row.key == "account" || row.key == "service") {
			return []chrome.Hint{{Key: "enter", Does: "open"}}
		}
		return nil
	}
	switch kind := place.setting.Kind; {
	case place.add:
		return []chrome.Hint{{Key: "enter", Does: "add"}}
	case kind == daemon.SettingMap && place.entry != "":
		return []chrome.Hint{{Key: "enter", Does: "edit"}, {Key: "ctrl+d", Does: "delete"}}
	case kind == daemon.SettingChoices && place.entry != "":
		return []chrome.Hint{{Key: chrome.HorizontalKeys, Does: "pick"}}
	case kind == daemon.SettingBoolean:
		return []chrome.Hint{{Key: "enter", Does: "toggle"}}
	case kind != daemon.SettingInfo && !place.inline():
		return []chrome.Hint{{Key: "enter", Does: "edit"}}
	default:
		return nil
	}
}

// status is the footer's one line: work in flight, the last refusal or
// notice, or how many extensions declare settings.
func (m *ConfigPageModel) status() (string, bool) {
	if m.Form != nil && !m.Saving && !m.Loading && m.Error == "" && m.Notice == "" {
		return "", false
	}
	switch {
	case m.Saving:
		return chrome.DefaultStyles.Busy.Render("saving…"), true
	case m.Loading:
		return chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Error != "":
		return chrome.DefaultStyles.Error.Render(m.Error), true
	case m.Notice != "":
		return notice(m.Notice, m.noticeWarns), true
	}
	if m.destination == terminalDisplay {
		return chrome.DefaultStyles.Faint.Render("this terminal"), false
	}
	if m.destination != "" {
		return chrome.DefaultStyles.Faint.Render("shared daemon"), false
	}
	return chrome.DefaultStyles.Faint.Render(counted(len(m.Sections), "section")), false
}

func (m *ConfigPageModel) footer(render chrome.FooterRenderer, width int) string {
	status, urgent := m.status()
	switch {
	case m.Form != nil:
		hints := []chrome.Hint{{Key: "enter", Does: "save"}, {Key: "ctrl+s", Does: "save"}, {Key: "esc", Does: "cancel"}}
		if m.Form.Setting.Kind == daemon.SettingMap {
			hints = append([]chrome.Hint{{Key: "tab", Does: "move"}}, hints...)
		}
		if m.Form.Setting.Kind == daemon.SettingMap && m.Form.Focus == 0 {
			hints[1].Does = "next"
		}
		return render(width, hints, status, urgent)
	case m.confirm.Asking():
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	place, ok := m.current()
	return render(width, m.hints(place, ok), status, urgent)
}

// summary is the highlighted row's place and rule, for a width too narrow for
// the detail pane.
func (m *ConfigPageModel) summary() string {
	place, ok := m.current()
	if !ok {
		return ""
	}
	if place.setting.Kind == daemon.SettingInfo {
		return place.setting.Saved.String()
	}
	return place.section.Name + " · " + configRule(place.setting)
}

// formList is the open form in the list's place, clipped to its rows.
func (m *ConfigPageModel) formList(width, height int, pick *terminalui.RowPick) []string {
	rows := inset(m.Form.view(width-1, pick))
	return rows[:min(len(rows), height)]
}

func (m *ConfigPageModel) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *ConfigPageModel) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	width := max(1, m.Width)
	lv := m.listView
	lv.Empty = "no settings"
	switch {
	case m.Loading:
		lv.Empty = "loading settings…"
	case m.Error != "" && len(m.Sections) == 0:
		lv.Empty = "could not load settings"
	}
	title := "/config"
	if m.destination != "" {
		title = "/settings › " + string(m.destination)
		if m.paneOwner != "" {
			title = "/settings › " + m.paneLabel
		}
	}
	frame := lv.frame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render(title), "", m.footer(render, width))
	switch {
	case m.Form != nil:
		frame.Filter, frame.Detail, frame.List = "", nil, func(w, h int) []string { return m.formList(w, h, frame.Pick) }
	case m.paneOwner != "":
		frame.Detail = nil
		if len(lv.rows) < 10 && lv.input.Value() == "" {
			frame.Filter = ""
		}
		lv.pick = frame.Pick
		frame.List = func(w, h int) []string { return lv.list(min(w, 76), h) }
		if place, ok := m.current(); ok {
			frame.Summary = place.setting.Description
			if place.setting.Kind == daemon.SettingInfo {
				frame.Summary = place.setting.Saved.String()
			}
		}
	default:
		frame.Summary = m.summary()
	}
	return frame
}

func (m *ConfigPageModel) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
