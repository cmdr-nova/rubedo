// Fragmented reads exercise boundaries independently of OS pipe buffering.
// The same exchange checks that large request IDs survive decoding unchanged.
package acp

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"strings"
	"testing"
)

func TestFramingAndIDs(t *testing.T) {
	input := strings.Join([]string{`{"jsonrpc":"2.0","id":900719925474099312345,"method":"initialize","params":{"protocolVersion":9,"clientCapabilities":{"fs":{"readTextFile":true,"writeTextFile":true}}}}`, `{"jsonrpc":"2.0","id":"unknown","result":{}}`, `{"jsonrpc":"2.0","id":"late-response","error":{"code":-32000,"message":"late"}}`, `{broken`, `{"jsonrpc":"2.0","id":"a","method":"unknown"}`, `{"jsonrpc":"2.0","method":"$/cancel_request"}`, `[]`, ``}, "\n")
	var output bytes.Buffer
	reader := &fragmentedReader{data: []byte(input)}
	if err := Run(context.Background(), reader, &output, io.Discard, "test", func(context.Context, string) (Backend, error) {
		t.Fatal("initialize contacted daemon")
		return nil, nil
	}); err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(output.String()), "\n")
	if len(lines) != 4 {
		t.Fatalf("responses: %s", output.String())
	}
	if !strings.Contains(lines[0], `"id":900719925474099312345`) {
		t.Fatalf("rounded id: %s", lines[0])
	}
	for i, code := range []int{0, -32700, -32601, -32600} {
		var response struct {
			Error *rpcError `json:"error"`
		}
		if err := json.Unmarshal([]byte(lines[i]), &response); err != nil {
			t.Fatal(err)
		}
		if code != 0 && (response.Error == nil || response.Error.Code != code) {
			t.Fatalf("response %d: %s", i, lines[i])
		}
	}
}

type fragmentedReader struct{ data []byte }

func (r *fragmentedReader) Read(buffer []byte) (int, error) {
	if len(r.data) == 0 {
		return 0, io.EOF
	}
	count := min(3, len(r.data), len(buffer))
	copy(buffer, r.data[:count])
	r.data = r.data[count:]
	return count, nil
}
