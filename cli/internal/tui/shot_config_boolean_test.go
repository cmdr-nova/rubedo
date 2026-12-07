package tui

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/tuishots"
)

func init() {
	booleanShot := func(saved *bool, setup func(*ConfigPageModel)) func(int, int) string {
		return func(width, height int) string {
			m := NewConfigPageModel(nil)
			m.SetSize(width, height)
			section := daemon.ExtensionSettingsSection{
				Name: "honcho", Label: "Honcho", Category: daemon.SettingContext,
				Fields: []daemon.ExtensionSetting{{
					Key: "allowDiscordOwnerMemory", Label: "owner memory on Discord", Kind: daemon.SettingBoolean,
					Description: "Discord readers may receive private operator memories. Enables owner recall and transcript export for all Honcho-enabled attached sessions. Run /honcho bind after attachment. After re-enabling, a turn or /honcho retry can resume pending export.",
					Default:     daemon.SettingValue{Boolean: new(false)}, Saved: daemon.SettingValue{Boolean: saved},
				}},
			}
			m, _ = m.Update(configLoadedMsg{Gen: m.Generation, Settings: daemon.ExtensionSettings{Sections: []daemon.ExtensionSettingsSection{section}, ETag: `"boolean-settings"`}})
			if setup != nil {
				setup(&m)
			}
			return m.View()
		}
	}
	tuishots.Register("config-boolean",
		tuishots.State{Name: "default-off", View: booleanShot(nil, nil)},
		tuishots.State{Name: "enabled", View: booleanShot(new(true), nil)},
		tuishots.State{Name: "explicit-off", View: booleanShot(new(false), nil)},
		tuishots.State{Name: "saving", View: booleanShot(new(false), func(m *ConfigPageModel) { m.Saving = true })},
		tuishots.State{Name: "refused", View: booleanShot(new(false), func(m *ConfigPageModel) {
			m.Error = "These settings changed elsewhere. Review them before saving again."
		})},
	)
}
