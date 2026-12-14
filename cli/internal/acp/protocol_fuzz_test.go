package acp

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"testing"
	"unicode/utf8"
)

// FuzzParseJSONRPC fuzzes the ACP JSON-RPC 2.0 frame parser along with
// capability and setup parameter decoding.
func FuzzParseJSONRPC(f *testing.F) {
	seeds := []string{
		``,
		`not json`,
		`null`,
		`[]`,
		`{}`,
		`{"jsonrpc":"1.0","id":1,"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"plan":{},"session":{"compaction":{},"notices":{}}}}}`,
		`{"jsonrpc":"2.0","id":"req-1","method":"session/new","params":{"cwd":"/tmp","mcpServers":[]}}`,
		`{"jsonrpc":"2.0","id":"req-2","method":"session/load","params":{"cwd":"/tmp","sessionId":"0194f2a0-1234-7000-8000-000000000001"}}`,
		`{"jsonrpc":"2.0","id":"req-3","method":"session/resume","params":{"cwd":"relative","sessionId":"bad"}}`,
		`{"jsonrpc":"2.0","id":900719925474099312345,"method":"session/prompt","params":{"sessionId":"s1","prompt":[]}}`,
		`{"jsonrpc":"2.0","id":-1,"method":"initialize","params":{"additionalDirectories":["/a","/b"],"replayFrom":{"type":"start"}}}`,
		`{"jsonrpc":"2.0","id":null,"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":true,"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":{"nested":1},"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":[1],"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":[]}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":null}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":"str"}`,
		`{"jsonrpc":"2.0","method":"$/cancel_request","params":{"id":1}}`,
		`{"jsonrpc":"2.0","method":"session/cancel"}`,
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true}}`,
		`{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"bad"}}`,
		`{"jsonrpc":"2.0","id":1,"result":{},"error":{}}`,
		`{"jsonrpc":"2.0","id":1}`,
		`{"jsonrpc":"2.0","result":{}}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}} trailing`,
		"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"text\":\"\xff\xfe\"}}",
		"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"\x00\"}",
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientCapabilities":{"plan":true,"session":{"compaction":null}}}}`,
	}
	for _, s := range seeds {
		f.Add([]byte(s))
	}

	f.Fuzz(func(t *testing.T, line []byte) {
		if len(line) > 64*1024 {
			return
		}
		req, rpcErr := parse(line)

		if !utf8.Valid(line) || !json.Valid(line) {
			if rpcErr == nil || rpcErr.Code != -32700 {
				t.Fatalf("malformed UTF-8/JSON %q: got err=%+v, want -32700", line, rpcErr)
			}
			return
		}

		if rpcErr != nil {
			switch rpcErr.Code {
			case -32700, -32600, -32602:
			default:
				t.Fatalf("unexpected rpcError code %d for %q", rpcErr.Code, line)
			}
			if rpcErr.Message == "" {
				t.Fatalf("empty rpcError message for %q", line)
			}
			if reason, _ := rpcErr.Data["reason"].(string); reason == "" {
				t.Fatalf("missing rpcError reason for %q", line)
			}
			return
		}

		// Valid parsed JSON-RPC 2.0 message invariants.
		if req.JSONRPC != "2.0" {
			t.Fatalf("accepted non-2.0 message: %+v", req)
		}
		if req.Method == "" {
			if req.ID == nil || (req.Result == nil) == (req.Error == nil) {
				t.Fatalf("accepted invalid JSON-RPC response: %+v", req)
			}
		} else {
			if req.ID != nil {
				var decoded any
				dec := json.NewDecoder(bytes.NewReader(req.ID))
				dec.UseNumber()
				if err := dec.Decode(&decoded); err != nil {
					t.Fatalf("accepted undecodable request ID %q: %v", req.ID, err)
				}
				switch decoded.(type) {
				case string, json.Number:
				default:
					t.Fatalf("accepted non-string/non-number request ID %q (%T)", req.ID, decoded)
				}
			}
			if len(req.Params) > 0 && req.Params[0] != '{' {
				t.Fatalf("accepted non-object params %q", req.Params)
			}
		}

		// Exercise secondary parameter decoders on every accepted message.
		caps := decodeClientCapabilities(req.Params)
		checkClientCapabilities(t, req.Params, caps)

		if setup, setupErr := parseSetup(req); setupErr == nil {
			if !filepath.IsAbs(setup.cwd) {
				t.Fatalf("parseSetup accepted non-absolute cwd %q", setup.cwd)
			}
			if req.Method != methodNew && !fullSessionID(setup.sessionID) {
				t.Fatalf("parseSetup accepted invalid sessionID %q for method %q", setup.sessionID, req.Method)
			}
		}

		_, _ = v2Setup(req)
		var decoded map[string]any
		_ = decodeParams(req.Params, &decoded)
	})
}

func checkClientCapabilities(t *testing.T, params json.RawMessage, got clientCapabilities) {
	t.Helper()
	var raw map[string]any
	if json.Unmarshal(params, &raw) != nil {
		if got.plan || got.compaction || got.notices {
			t.Fatalf("invalid params produced non-zero capabilities: %+v", got)
		}
		return
	}
	cc, _ := raw["clientCapabilities"].(map[string]any)
	_, wantPlan := cc["plan"].(map[string]any)
	session, _ := cc["session"].(map[string]any)
	_, wantCompaction := session["compaction"].(map[string]any)
	_, wantNotices := session["notices"].(map[string]any)
	if got.plan != wantPlan || got.compaction != wantCompaction || got.notices != wantNotices {
		t.Fatalf("decodeClientCapabilities(%s) = %+v, want {plan:%v compaction:%v notices:%v}", params, got, wantPlan, wantCompaction, wantNotices)
	}
}
