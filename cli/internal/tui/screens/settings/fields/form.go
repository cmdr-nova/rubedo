package fields

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"strconv"
	"strings"

	"albedo/cli/internal/tui/screens/settings/forms"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// The form's fields: a map entry takes a name and a value, every other kind
// only a value.
const (
	configFieldName  = "name"
	configFieldValue = "value"
)

// configForm edits one declared setting, or one entry of a map setting: the
// value it takes, with what the kind accepts and the default that applies
// while nothing is saved. The daemon stays the authority on what a whole
// section accepts, so a value the form cannot tell is wrong is still sent and
// its refusal shown.
type configForm struct {
	forms.Form

	// Section is the name of the section the setting belongs to.
	Section string
	// Entry is the map entry being edited, or empty when adding one.
	Entry   string
	Setting daemon.ExtensionSetting
}

func newConfigForm(place configPlace) *configForm {
	f := &configForm{Section: place.section.Name, Setting: place.setting, Entry: place.entry}
	f.Form = forms.New(f.fields())
	value := f.Setting.Saved.String()
	if f.Setting.Kind == daemon.SettingMap {
		value = f.Setting.Saved.Map[f.Entry]
		f.Inputs[configFieldName].SetValue(f.Entry)
	}
	f.Inputs[configFieldValue].SetValue(value)
	if f.Entry != "" {
		f.Focus = 1
	}
	f.FocusField(f.fields()[f.Focus])
	return f
}

func (f *configForm) fields() []string {
	if f.Setting.Kind == daemon.SettingMap {
		return []string{configFieldName, configFieldValue}
	}
	return []string{configFieldValue}
}

// update handles one key or paste; submit reports that the form should be
// saved.
func (f *configForm) update(msg tea.Msg) (submit bool, cmd tea.Cmd) {
	fields := f.fields()
	if submit, handled := f.Key(msg, fields, 0); handled {
		return submit, nil
	}
	input := f.Inputs[fields[f.Focus]]
	next, cmd := input.Update(msg)
	*input = next
	return false, cmd
}

// value is every field's text, so a change to any of them shows.
func (f *configForm) value() string {
	var values []string
	for _, field := range f.fields() {
		values = append(values, f.Value(field))
	}
	return strings.Join(values, "=")
}

// problem is what the typed text does not satisfy, or empty when the form
// cannot tell better. Text counts its bytes because that is what the daemon
// limits.
func (f *configForm) problem() string {
	text := f.Value(configFieldValue)
	if f.Setting.Kind == daemon.SettingMap {
		if name := f.Value(configFieldName); name != f.Entry && f.Setting.Saved.Map[name] != "" {
			return name + " is already in " + f.Setting.Label
		}
		return ""
	}
	if f.Setting.Kind == daemon.SettingText {
		switch {
		case text == "" && !f.Setting.AllowEmpty:
			return "enter a value"
		case len(text) > daemon.SettingTextLimit:
			return fmt.Sprintf("at most %d bytes; this is %d", daemon.SettingTextLimit, len(text))
		}
		return ""
	}
	number, err := strconv.ParseInt(text, 10, 64)
	if err == nil && (f.withinRange(number) || f.Setting.Kind == daemon.SettingLimit && number == daemon.SettingNoLimit) {
		return ""
	}
	return "enter " + configRule(f.Setting)
}

func (f *configForm) withinRange(number int64) bool {
	if f.Setting.Minimum != nil && number < *f.Setting.Minimum {
		return false
	}
	return f.Setting.Maximum == nil || number <= *f.Setting.Maximum
}

// encoded is the value to save: the text itself for a text setting, a whole
// number for an integer or limit one, and for a map entry the whole map with
// the entry in place. It refuses what the form can already tell is wrong, so a
// typo never reaches the daemon.
func (f *configForm) encoded() (json.RawMessage, error) {
	if problem := f.problem(); problem != "" {
		return nil, errors.New(problem)
	}
	text := f.Value(configFieldValue)
	switch f.Setting.Kind {
	case daemon.SettingText:
		return json.Marshal(text)
	case daemon.SettingMap:
		name := f.Value(configFieldName)
		if name == "" || text == "" {
			return nil, errors.New("enter a name and a value")
		}
		entries := maps.Clone(f.Setting.Saved.Map)
		if entries == nil {
			entries = map[string]string{}
		}
		delete(entries, f.Entry)
		entries[name] = text
		return configObject(entries), nil
	case daemon.SettingBoolean, daemon.SettingInteger, daemon.SettingLimit, daemon.SettingInfo, daemon.SettingChoices:
	}
	number, _ := strconv.ParseInt(text, 10, 64)
	return json.Marshal(number)
}

// configObject is a map or choices value to save, nil when it holds nothing,
// which unsets it.
func configObject(entries map[string]string) json.RawMessage {
	if len(entries) == 0 {
		return nil
	}
	value, err := json.Marshal(entries)
	if err != nil {
		return nil
	}
	return value
}

// view is the form's rows; footer is its keys, shown in the screen's footer.
func (f *configForm) view(width int, pick *terminalui.RowPick) []string {
	// The label column is fixed and the value takes what is left, so a long
	// declared label is cut here instead of pushing the row past the frame.
	const labelWidth = 16
	f.Fit(width - labelWidth - 3)
	rows := []string{chrome.DefaultStyles.Bold.Render("edit " + f.Section + " · " + f.Setting.Key)}
	for i, field := range f.fields() {
		label := map[string]string{configFieldName: "Name", configFieldValue: "Value"}[field]
		if f.Setting.Kind != daemon.SettingMap {
			label = ansi.Truncate(f.Setting.Label, labelWidth-1, "…")
		}
		pick.Row(len(rows), i, f.Focus)
		rows = append(rows, forms.Row(i == f.Focus, label, labelWidth, f.Inputs[field].View(), width))
	}
	return append(rows, chrome.DefaultStyles.Faint.Render(configContext(f.Setting)))
}

// configContext is the line under the fields: what a map entry holds, or what
// applies while nothing is saved and what the kind accepts.
func configContext(setting daemon.ExtensionSetting) string {
	if setting.Kind == daemon.SettingMap {
		return setting.Description
	}
	return "default " + configDefault(setting) + " · " + configRule(setting)
}

// configRule says what the setting accepts, as the end of a sentence.
func configRule(setting daemon.ExtensionSetting) string {
	if setting.Kind == daemon.SettingChoices {
		rule := "a choice per row: " + strings.Join(setting.Options, ", ")
		if setting.OptionsFrom != "" {
			rule += ", or a name from " + setting.OptionsFrom
		}
		return rule
	}
	if setting.Kind == daemon.SettingMap {
		return fmt.Sprintf("up to %d names, each with a value", daemon.SettingMapEntries)
	}
	if setting.Kind == daemon.SettingBoolean {
		return "true or false"
	}
	if setting.Kind == daemon.SettingText {
		return fmt.Sprintf("text of at most %d bytes", daemon.SettingTextLimit)
	}
	rule := "a whole number"
	if setting.Minimum != nil && setting.Maximum != nil {
		rule = fmt.Sprintf("a whole number from %d to %d", *setting.Minimum, *setting.Maximum)
	}
	if setting.Kind == daemon.SettingLimit {
		rule += fmt.Sprintf(", or %d for no limit", daemon.SettingNoLimit)
	}
	return rule
}

// configValue renders a set value as a reader sees it: a limit's no-limit
// value reads as unlimited.
func configValue(setting daemon.ExtensionSetting, value daemon.SettingValue) string {
	if setting.Kind == daemon.SettingLimit && value.Number != nil && *value.Number == daemon.SettingNoLimit {
		return "unlimited"
	}
	if setting.Kind == daemon.SettingMap && len(value.Map) == 0 {
		return "empty"
	}
	return value.String()
}

// configDefault names what applies while nothing is saved; the description
// says what leaving an unset setting alone means.
func configDefault(setting daemon.ExtensionSetting) string {
	if !setting.Default.Set() {
		return "unset"
	}
	return configValue(setting, setting.Default)
}

// configSaved names the saved value, or that there is none.
func configSaved(setting daemon.ExtensionSetting) string {
	if !setting.Saved.Set() {
		return "not saved"
	}
	return configValue(setting, setting.Saved)
}
