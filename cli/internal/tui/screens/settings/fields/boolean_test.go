package fields

import (
	"strconv"
	"testing"

	"pgregory.net/rapid"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"
)

func TestConfigBooleanDefaultAndTogglePreserveSavedFalse(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		defaultState := rapid.IntRange(0, 2).Draw(rt, "default")
		savedState := rapid.IntRange(0, 2).Draw(rt, "saved")
		setting := daemon.ExtensionSetting{Kind: daemon.SettingBoolean}
		shown := "unset"
		effective := false
		if defaultState != 0 {
			value := defaultState == 2
			setting.Default.Boolean = &value
			shown = strconv.FormatBool(value)
			effective = value
		}
		if savedState != 0 {
			value := savedState == 2
			setting.Saved.Boolean = &value
			effective = value
		}
		if got := configDefault(setting); got != shown {
			rt.Fatalf("declared default=%q, want %q", got, shown)
		}
		if got := nextBooleanValue(setting); got != !effective {
			rt.Fatalf("next value=%v for effective %v", got, effective)
		}
	})
}
