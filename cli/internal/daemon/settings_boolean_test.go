package daemon

import (
	"encoding/json"
	"testing"

	"pgregory.net/rapid"

	"albedo/cli/internal/testutil/property"
)

func TestDeclaredBooleanSettingKeepsFalseDistinctFromUnset(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		state := rapid.IntRange(0, 2).Draw(rt, "nullable Boolean")
		raw := "null"
		switch state {
		case 1:
			raw = "false"
		case 2:
			raw = "true"
		}
		got, err := declaredValue(SettingBoolean, json.RawMessage(raw))
		if err != nil {
			rt.Fatal(err)
		}
		if got.Set() != (state != 0) || (got.Boolean != nil) != (state != 0) {
			rt.Fatalf("lost presence for %s", raw)
		}
		if state != 0 && *got.Boolean != (state == 2) {
			rt.Fatalf("wrong Boolean for %s", raw)
		}
	})
}

func TestDeclaredBooleanSettingRejectsNonBooleanValues(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		raw := rapid.SampledFrom([]string{`0`, `1`, `"true"`, `"false"`, `{}`, `[]`}).Draw(rt, "invalid Boolean")
		if _, err := declaredValue(SettingBoolean, json.RawMessage(raw)); err == nil {
			rt.Fatalf("accepted %s", raw)
		}
	})
}
