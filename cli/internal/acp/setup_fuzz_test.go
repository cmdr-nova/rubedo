package acp

import (
	"bytes"
	"encoding/json"
	"fmt"
	"reflect"
	"strings"
	"testing"

	"albedo/cli/internal/daemon/protocol"
)

// Each byte chooses a server name and a wire variant. The model records the
// expected supported subsequence and the first entry that should reject setup.
func FuzzEditorMCPServers(f *testing.F) {
	f.Add([]byte{0, 9, 18, 24})
	f.Add([]byte{1, 0})
	for i := byte(3); i < 8; i++ {
		f.Add([]byte{2, 8 + i})
	}
	f.Fuzz(func(t *testing.T, choices []byte) {
		if len(choices) > 64 {
			choices = choices[:64]
		}
		const secret = "credential-canary" //nolint:gosec // G101: synthetic fuzz canary, not a real secret
		var raw []json.RawMessage
		want := []protocol.ACPMCPServer{}
		var skipped []string
		seen := map[string]bool{}
		var badName, badField string
		for _, choice := range choices {
			name := fmt.Sprintf("editor-%d", choice/8)
			server := protocol.ACPMCPServer{Name: name, Command: "/bin/mcp", Args: []string{secret}, Env: []protocol.ACPEnvVariable{{Name: "TOKEN", Value: secret}}}
			wire := map[string]any{"name": name, "command": server.Command, "args": server.Args, "env": server.Env}
			field := ""
			switch choice % 8 {
			case 0:
				want = append(want, server)
			case 1:
				server = protocol.ACPMCPServer{
					Name: name, Type: "http", URL: "http://127.0.0.1/mcp",
					Headers: []protocol.ACPHTTPHeader{{Name: "Authorization", Value: secret}},
				}
				wire = map[string]any{"name": name, "type": server.Type, "url": server.URL, "headers": server.Headers}
				want = append(want, server)
			case 2:
				wire = map[string]any{"name": name, "type": "sse", "url": secret}
				if badName == "" && !seen[name] {
					skipped = append(skipped, fmt.Sprintf("%q", name), "sse")
				}
			case 3:
				field = "command"
				wire[field] = secret
			case 4:
				field = "args"
				wire[field] = []any{nil}
			case 5:
				field = "env"
				wire[field] = []any{map[string]string{"name": secret}}
			case 6:
				field = "type"
				wire[field] = secret
			case 7:
				field = "args"
				delete(wire, field)
			}
			if badName == "" {
				if seen[name] {
					badName, badField = name, "Duplicate"
				} else if field != "" {
					badName, badField = name, field
				}
			}
			seen[name] = true
			item, err := json.Marshal(wire)
			if err != nil {
				t.Fatal(err)
			}
			raw = append(raw, item)
		}
		var diagnostics bytes.Buffer
		a := adapter{diagnostics: &diagnostics}
		got, err := a.decodeMCPServers(raw)
		if badName == "" {
			if err != nil || !reflect.DeepEqual(got, want) {
				t.Fatalf("got %v, %v; want %v", got, err, want)
			}
		} else if err == nil || got != nil || !strings.Contains(err.Message, fmt.Sprintf("%q", badName)) || !strings.Contains(err.Message, badField) || strings.Contains(err.Message, secret) {
			t.Fatalf("expected rejection for %s %s, got %v, %v", badName, badField, got, err)
		}
		log := diagnostics.String()
		if strings.Contains(log, secret) || strings.Count(log, "\n") != len(skipped)/2 {
			t.Fatalf("unexpected diagnostics %q", log)
		}
		for i, line := range strings.Split(strings.TrimSuffix(log, "\n"), "\n") {
			if log != "" && (!strings.Contains(line, skipped[2*i]) || !strings.Contains(line, skipped[2*i+1])) {
				t.Fatalf("unexpected diagnostic %q", line)
			}
		}
	})
}
