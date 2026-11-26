package tui

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/tuishots"
)

func init() {
	tool := daemon.SignIn{Provider: "honcho", Label: "Honcho", Kind: "service", Detail: "conversation memory", Flows: []string{"browser"}}
	index := func(query string) func(int, int) string {
		return func(w, h int) string {
			m := newSettingsIndex(true)
			m.panes = extensionPanes([]daemon.GlobalExtension{{ID: "honcho", Enabled: true}}, []daemon.ExtensionSettingsSection{{Name: "honcho", Label: "Honcho", Fields: []daemon.ExtensionSetting{{Key: "workspace"}}}}, daemon.SignIns{Logins: []daemon.SignIn{tool}}, true)
			m.setDestinations(true)
			m.SetSize(w, h)
			for _, key := range typedKeys(query) {
				m, _ = m.Update(key)
			}
			return m.Page().Render(w, h, pageTheme())
		}
	}
	tools := func(m *LoginModel) {
		m.destination = toolSignIns
		m.SignIns = append(m.SignIns, tool)
	}
	tuishots.Register("settings",
		tuishots.State{Name: "index", View: index("")},
		tuishots.State{Name: "find-tool", View: index("honcho")},
		tuishots.State{Name: "no-match", View: index("qqqq")},
		tuishots.State{Name: "tool-sign-ins", View: accountsShot(tools)},
		tuishots.State{Name: "empty", View: accountsShot(func(m *LoginModel) { m.destination = toolSignIns })},
		tuishots.State{Name: "error", View: accountsShot(func(m *LoginModel) {
			m.destination = toolSignIns
			m.loaded = false
			m.Error = "daemon connection unavailable"
		})},
		tuishots.State{Name: "device-code", View: accountsShot(func(m *LoginModel) {
			tools(m)
			m.signInInline(tool.Provider, "")
			*m, _ = m.Update(signInStartedMsg{Gen: m.Generation, ID: "device", URL: "https://app.honcho.dev/device"})
			*m, _ = m.Update(signInStatusMsg{Gen: m.Generation, ID: "device", State: "waiting", Instructions: "enter code DEMO-2468 at https://app.honcho.dev/device"})
		})},
		tuishots.State{Name: "sign-out", View: accountsShot(func(m *LoginModel) {
			tools(m)
			m.Accounts = append(m.Accounts, daemon.Account{Provider: tool.Provider, ID: "demo", Label: "demo account", Kind: "service", Source: "saved"})
		}, PickerSelectMsg{ID: rowAccount + "demo"})},
	)
}
