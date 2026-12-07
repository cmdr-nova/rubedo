package tui

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

func TestTerminalPrefsSaveFromConfigAndApplyLive(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	before := prefs
	t.Cleanup(func() { prefs = before })
	path := filepath.Join(home, prefsFile)
	if err := os.WriteFile(path, []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	prefs.Names = namesPretty
	LoadPrefs()
	if prefs.Names != namesIDs {
		t.Fatal("a damaged tui.json must fall back to the defaults")
	}
	if err := os.WriteFile(path, []byte(`{"theme":"dusk"}`), 0o600); err != nil {
		t.Fatal(err)
	}

	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	chat := NewChatModel(&daemon.Session{ID: "session", Provider: "work", Model: "gpt-5", Effort: "xhigh"}, daemon.NewChatClient(conn, "session"))
	defer chat.Close()
	chat, _ = chat.Update(chatModelNameMsg{SessionID: chat.SessionID, Generation: chat.Generation, Profile: chat.Provider, Model: chat.Model, Label: "GPT-5"})
	if header := chat.header(120); !strings.Contains(header, "gpt-5:xhigh") {
		t.Fatalf("ids are the default: %q", header)
	}

	page := NewConfigPageModel(nil)
	page.SetSize(120, 30)
	page, _ = page.Update(configLoadedMsg{Gen: page.Generation, Settings: daemon.ExtensionSettings{Sections: gallerySections, ETag: `"settings-a"`}})
	for range 64 {
		if place, _ := page.current(); place.entry == prefsModelNames {
			break
		}
		page, _ = page.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	}
	for _, want := range []string{"gpt-5 · extra high", "GPT-5 · Extra high"} {
		var cmd tea.Cmd
		page, cmd = page.Update(tea.KeyPressMsg{Code: tea.KeyRight})
		page, _ = page.Update(cmd())
		//nolint:gosec // G304: path is the temp prefs file created by this test.
		if data, _ := os.ReadFile(path); !strings.Contains(string(data), `"theme": "dusk"`) {
			t.Fatalf("tui.json after the pick: %s", data)
		}
		if header := chat.header(120); !strings.Contains(header, want) {
			t.Fatalf("the open chat after the pick: %q, want %q", header, want)
		}
	}
	prefs = terminalPrefs{}
	LoadPrefs()
	if prefs.Names != namesPretty {
		t.Fatalf("tui.json did not read back as names: %v", prefs.Names)
	}

	page, cmd := page.Update(tea.KeyPressMsg{Code: tea.KeyRight})
	page, _ = page.Update(cmd())
	//nolint:gosec // G304: path is the temp prefs file created by this test.
	if data, _ := os.ReadFile(path); strings.Contains(string(data), "modelNames") || !strings.Contains(string(data), "dusk") || prefs.Names != namesIDs {
		t.Fatalf("picking ids again must drop the key and keep the rest: %s", data)
	}
	if !strings.Contains(page.View(), "claude-opus-5-5") {
		t.Fatal("the row shows the default again")
	}
}
