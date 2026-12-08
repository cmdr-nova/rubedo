package daemon

import (
	"encoding/json"
	"testing"

	"albedo/cli/internal/daemon/protocol"
)

const shellFixture = `{"id":"01a0fcea-2b00-7000-8000-000000000001","command":"echo hi","status":"completed","exit_code":0,"output":"hi\n","output_bytes":3,"truncated":false,"error":null,"history_seq":42}`

func TestShellCommandStreamEventWireShape(t *testing.T) {
	got, ok, err := decodeChatEvent(json.RawMessage(`{"type":"shell_command","sequence":8,"data":{"shell_command":` + shellFixture + `}}`))
	if err != nil {
		t.Fatal(err)
	}
	if !ok || got.Type != EventShellCommand || got.ShellCommand == nil || got.ShellCommand.ID != "01a0fcea-2b00-7000-8000-000000000001" {
		t.Fatalf("decoded shell event: %#v", got)
	}
}

func TestShellCommandCommittedHistoryPart(t *testing.T) {
	parts, err := decodeHistoryParts([]json.RawMessage{json.RawMessage(`{"kind":"json","field":"shell_command","value":` + shellFixture + `}`)})
	if err != nil {
		t.Fatal(err)
	}
	event, err := historyEntryEvent(historyEntry{wire: protocol.HistoryEntry{ID: "entry-id", Position: 42, Kind: "shell_command"}, parts: parts})
	if err != nil {
		t.Fatal(err)
	}
	if event.Type != EventShellCommand || event.ShellCommand == nil || event.Position != 42 {
		t.Fatalf("history projection: %#v", event)
	}
}
