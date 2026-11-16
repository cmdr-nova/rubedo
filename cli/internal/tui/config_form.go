package tui

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// configFieldValue is the form's one field.
const configFieldValue = "value"

// configForm edits one declared setting: the value it takes, with what the
// kind accepts and the default that applies while nothing is saved. The
// daemon stays the authority on what a whole section accepts, so a value the
// form cannot tell is wrong is still sent and its refusal shown.
type configForm struct {
	form
	// Section is the name of the section the setting belongs to.
	Section string
	Setting daemon.ExtensionSetting
	// A choices setting picks one of Options, or nothing, for each of Rows;
	// Focus is the row picking.
	Rows    []protocol.DeclaredSettingRow
	Options []string
	Picks   map[string]string
}

func newConfigForm(section daemon.ExtensionSettingsSection, setting daemon.ExtensionSetting) *configForm {
	f := &configForm{Section: section.Name, Setting: setting, form: newForm([]string{configFieldValue})}
	input, value := f.Inputs[configFieldValue], setting.Saved.String()
	if setting.Kind == daemon.SettingMap {
		value, input.Placeholder = configPairsLine(setting.Saved.Map), "name=value name2=value"
	}
	if setting.Kind == daemon.SettingChoices {
		f.Rows, f.Picks = slices.Clone(setting.Rows), map[string]string{}
		maps.Copy(f.Picks, setting.Saved.Map)
		for _, name := range slices.Sorted(maps.Keys(f.Picks)) {
			if !slices.ContainsFunc(f.Rows, func(row protocol.DeclaredSettingRow) bool { return row.Name == name }) {
				f.Rows = append(f.Rows, protocol.DeclaredSettingRow{Name: name, Unset: "unset"})
			}
		}
		f.Options = slices.Clone(setting.Options)
		if i := slices.IndexFunc(section.Fields, func(field daemon.ExtensionSetting) bool { return field.Key == setting.OptionsFrom }); i >= 0 {
			f.Options = append(f.Options, slices.Sorted(maps.Keys(section.Fields[i].Saved.Map))...)
		}
	}
	input.SetValue(value)
	f.focus(configFieldValue)
	return f
}

// update handles one key or paste; submit reports that the form should be
// saved.
func (f *configForm) update(msg tea.Msg) (submit bool, cmd tea.Cmd) {
	if f.Setting.Kind == daemon.SettingChoices {
		return f.pick(msg), nil
	}
	if submit, handled := f.key(msg, []string{configFieldValue}, 0); handled {
		return submit, nil
	}
	input := f.Inputs[configFieldValue]
	next, cmd := input.Update(msg)
	*input = next
	return false, cmd
}

// pick moves between rows and steps the focused row through unset and the
// options, wrapping around.
func (f *configForm) pick(msg tea.Msg) (submit bool) {
	key, _ := msg.(tea.KeyPressMsg)
	by := map[string]int{"left": -1, "right": 1, "up": -1, "shift+tab": -1, "down": 1, "tab": 1}[key.String()]
	switch s := key.String(); {
	case s == "enter" || s == "ctrl+s":
		return true
	case len(f.Rows) == 0:
	case s == "left" || s == "right":
		options := append([]string{""}, f.Options...)
		name := f.Rows[f.Focus].Name
		next := options[(max(0, slices.Index(options, f.Picks[name]))+by+len(options))%len(options)]
		if f.Picks[name] = next; next == "" {
			delete(f.Picks, name)
		}
	case by != 0:
		f.Focus = (f.Focus + by + len(f.Rows)) % len(f.Rows)
	}
	return false
}

// value is the field's text without surrounding space.
func (f *configForm) value() string { return f.form.value(configFieldValue) }

// problem is what the typed text does not satisfy, or empty when the form
// cannot tell better. Text counts its bytes because that is what the daemon
// limits.
func (f *configForm) problem() string {
	text := f.value()
	if f.Setting.Kind == daemon.SettingChoices {
		return ""
	}
	if f.Setting.Kind == daemon.SettingMap {
		if _, err := configPairs(text); err != nil {
			return err.Error()
		}
		return ""
	}
	if f.Setting.Kind == daemon.SettingText {
		switch {
		case text == "":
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
// number for an integer or limit one, an object for a map one, where a blank
// line unsets it. It refuses what the form can already
// tell is wrong, so a typo never reaches the daemon.
func (f *configForm) encoded() (json.RawMessage, error) {
	if problem := f.problem(); problem != "" {
		return nil, errors.New(problem)
	}
	switch f.Setting.Kind {
	case daemon.SettingText:
		return json.Marshal(f.value())
	case daemon.SettingMap:
		// A blank line reads as a nil map, which marshals to null.
		pairs, _ := configPairs(f.value())
		return json.Marshal(pairs)
	case daemon.SettingChoices:
		if len(f.Picks) == 0 {
			return json.RawMessage("null"), nil
		}
		return json.Marshal(f.Picks)
	}
	number, _ := strconv.ParseInt(f.value(), 10, 64)
	return json.Marshal(number)
}

// view is the form's rows; footer is its keys, shown in the screen's footer.
func (f *configForm) view(width, height int) []string {
	// The label column is fixed and the value takes what is left, so a long
	// declared label is cut here instead of pushing the row past the frame.
	const labelWidth = 16
	f.fit(width - labelWidth - 3)
	rows := []string{DefaultStyles.Bold.Render("edit " + f.Section + " · " + f.Setting.Key)}
	if f.Setting.Kind != daemon.SettingChoices {
		label := ansi.Truncate(f.Setting.Label, labelWidth-1, "…")
		rows = append(rows, formRow(true, label, labelWidth, f.Inputs[configFieldValue].View(), width))
	} else if len(f.Rows) == 0 {
		rows = append(rows, DefaultStyles.Faint.Render("  nothing to choose for"))
	}
	// Rows past the height scroll to keep the focused one in view.
	shown := max(1, height-2)
	start := max(0, min(f.Focus-shown/2, len(f.Rows)-shown))
	for i, row := range f.Rows[start:min(len(f.Rows), start+shown)] {
		value, focused := DefaultStyles.Faint.Render(row.Unset), start+i == f.Focus
		if pick, ok := f.Picks[row.Name]; ok {
			value = pick
		}
		if focused {
			value = "‹ " + value + " ›"
		}
		rows = append(rows, formRow(focused, ansi.Truncate(row.Name, labelWidth-1, "…"), labelWidth, value, width))
	}
	return append(rows, DefaultStyles.Faint.Render(configContext(f.Setting)))
}

// configContext is the line under the value field: what applies while nothing
// is saved, and what the kind accepts.
func configContext(setting daemon.ExtensionSetting) string {
	if setting.Kind == daemon.SettingChoices {
		return configRule(setting)
	}
	return "default " + configDefault(setting) + " · " + configRule(setting)
}

// configRule says what the setting accepts, as the end of a sentence.
func configRule(setting daemon.ExtensionSetting) string {
	if setting.Kind == daemon.SettingChoices {
		return "a choice per row: " + strings.Join(setting.Options, ", ") + ", or a name from " + setting.OptionsFrom
	}
	if setting.Kind == daemon.SettingMap {
		return "name=value pairs separated by spaces, or blank to unset"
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

// configPairs reads a map setting's line, split the way the MCP form splits
// environment variables; a blank line is nil, which unsets the setting.
func configPairs(line string) (map[string]string, error) {
	entries, err := splitCommand(line)
	if err != nil {
		return nil, err
	}
	if len(entries) > daemon.SettingMapEntries {
		return nil, fmt.Errorf("at most %d pairs; this is %d", daemon.SettingMapEntries, len(entries))
	}
	var pairs map[string]string
	for _, entry := range entries {
		name, value, ok := strings.Cut(entry, "=")
		switch {
		case !ok || name == "":
			return nil, fmt.Errorf("%s is not name=value", entry)
		case strings.TrimSpace(value) == "":
			return nil, fmt.Errorf("%s: enter a value after =", name)
		case pairs[name] != "":
			return nil, fmt.Errorf("%s appears twice", name)
		}
		if pairs == nil {
			pairs = map[string]string{}
		}
		pairs[name] = value
	}
	return pairs, nil
}

// configPairsLine is a saved map as the line configPairs reads back.
func configPairsLine(pairs map[string]string) string {
	entries := make([]string, 0, len(pairs))
	for _, name := range slices.Sorted(maps.Keys(pairs)) {
		entries = append(entries, quoteArg(name+"="+pairs[name]))
	}
	return strings.Join(entries, " ")
}
