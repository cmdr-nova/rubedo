package testwire

import (
	_ "embed"
	"encoding/json"
)

// StatsReport is GET /stats for a year of real use: what one person's daemon
// remembered of 2026, with the home directory renamed.
//
//go:embed testdata/stats-2026.json
var StatsReport []byte

// WrappedState is GET /wrapped for the same year, ready and not yet seen. Its
// kaomoji counts are made up.
//
//go:embed testdata/wrapped-2026.json
var WrappedState []byte

// ServerWith is Server advertising these capabilities too, each at version 1.
func ServerWith(capabilities ...string) []byte {
	var resource map[string]any
	if err := json.Unmarshal([]byte(Server), &resource); err != nil {
		panic(err)
	}
	advertised, ok := resource["capabilities"].(map[string]any)
	if !ok {
		panic("Server has no capabilities")
	}
	for _, name := range capabilities {
		advertised[name] = 1
	}
	data, err := json.Marshal(resource)
	if err != nil {
		panic(err)
	}
	return data
}
