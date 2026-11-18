package tui

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"unicode"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

// kept in tui.json on this machine, not in the daemon's settings
type terminalPrefs struct {
	AssistantName string
	Names         nameStyle
}

type nameStyle int

const (
	namesIDs nameStyle = iota
	namesLowercase
	namesPretty
)

var nameStyleNames = [...]string{"ids", "lowercase", "names"}

func (s nameStyle) String() string { return nameStyleNames[s] }

// /config shows each style by how it writes one model
var nameStyleExamples = [...]string{"claude-opus-5-5", "claude opus 5.5", "Claude Opus 5.5"}

// an unknown name reads as ids, the default
func parseNameStyle(names []string, name string) nameStyle {
	return nameStyle(max(0, slices.Index(names, name)))
}

var prefs terminalPrefs

const configTerminal daemon.SettingCategory = "terminal"

const (
	prefsFile       = "tui.json"
	prefsModelNames = "model names"
)

func prefsPath() string { return filepath.Join(config.HomeDir(), prefsFile) }

func LoadPrefs() { prefs = prefsFrom(readPrefFields()) }

func readPrefFields() map[string]json.RawMessage {
	data, err := os.ReadFile(prefsPath())
	if err != nil {
		return nil
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(data, &fields) != nil {
		return nil
	}
	return fields
}

func prefsFrom(fields map[string]json.RawMessage) terminalPrefs {
	var names string
	_ = json.Unmarshal(fields["modelNames"], &names)
	var name string
	_ = json.Unmarshal(fields["assistantName"], &name)
	return terminalPrefs{AssistantName: cleanAssistantName(name), Names: parseNameStyle(nameStyleNames[:], names)}
}

func cleanAssistantName(name string) string {
	return strings.Join(strings.FieldsFunc(name, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }), " ")
}

// keeps keys it doesn't know, because other versions share the file
func savePrefs(p terminalPrefs) error {
	fields := readPrefFields()
	if fields == nil {
		fields = map[string]json.RawMessage{}
	}
	delete(fields, "assistantName")
	if p.AssistantName != "" {
		fields["assistantName"], _ = json.Marshal(p.AssistantName)
	}
	delete(fields, "modelNames")
	if p.Names != namesIDs {
		fields["modelNames"], _ = json.Marshal(p.Names.String())
	}
	data, err := json.MarshalIndent(fields, "", "  ")
	if err != nil {
		return err
	}
	path := prefsPath()
	if err = os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), "."+prefsFile+"-")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err = tmp.Write(append(data, '\n')); err != nil {
		tmp.Close()
		return err
	}
	if err = tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

func terminalSection() daemon.ExtensionSettingsSection {
	var saved daemon.SettingValue
	if prefs.Names != namesIDs {
		saved.Map = map[string]string{prefsModelNames: nameStyleExamples[prefs.Names]}
	}
	var assistant daemon.SettingValue
	if prefs.AssistantName != "" {
		name := prefs.AssistantName
		assistant.Text = &name
	}
	return daemon.ExtensionSettingsSection{
		Name:        prefsFile,
		Label:       "Display",
		Category:    configTerminal,
		Description: "Saved in " + prefsFile + " under the albedo home, for this terminal client only.",
		Fields: []daemon.ExtensionSetting{{
			Key:         "display",
			Label:       "Names",
			Description: "Model and reasoning levels by the ids the daemon uses, or by the catalog's names, in lowercase or as written.",
			Kind:        daemon.SettingChoices,
			Rows:        []protocol.DeclaredSettingRow{{Name: prefsModelNames, Unset: nameStyleExamples[namesIDs]}},
			Options:     nameStyleExamples[1:],
			Saved:       saved,
		}, {
			Key:         "assistantName",
			Label:       "Assistant name",
			Description: "Name above assistant replies. Press Ctrl+X to restore albedo.",
			Kind:        daemon.SettingText,
			Saved:       assistant,
		}},
	}
}

func saveTerminalPref(key string, value json.RawMessage) (terminalPrefs, error) {
	p := prefsFrom(readPrefFields())
	if key == "assistantName" {
		var name string
		if len(value) > 0 {
			if err := json.Unmarshal(value, &name); err != nil {
				return p, err
			}
		}
		p.AssistantName = cleanAssistantName(name)
		return p, savePrefs(p)
	}
	var picks map[string]string
	_ = json.Unmarshal(value, &picks)
	p.Names = parseNameStyle(nameStyleExamples[:], picks[prefsModelNames])
	return p, savePrefs(p)
}
