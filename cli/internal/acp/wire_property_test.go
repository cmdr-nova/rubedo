package acp

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"strings"
	"sync/atomic"
	"testing"

	"pgregory.net/rapid"

	"albedo/cli/internal/testutil/property"
)

// A wire message and the answer the editor must get: none for a
// notification, else the id it carries (null when the line could not name
// one) and the error code, 0 for a result.
type wireCase struct {
	line   string
	id     string
	answer bool
	code   int
}

func drawWireCase(t *rapid.T) wireCase {
	id := rapid.SampledFrom([]string{`1`, `0`, `-3`, `900719925474099312345`, `"request-9"`, `""`, `"ü"`}).Draw(t, "id")
	switch rapid.IntRange(0, 7).Draw(t, "message") {
	case 0:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `,"method":"initialize","params":{"protocolVersion":1}}`, answer: true, id: id}
	case 1:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `,"method":"no/such-method","params":{}}`, answer: true, id: id, code: -32601}
	case 2:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `,"method":"authenticate","params":{"methodId":"terminal"}}`, answer: true, id: id, code: -32602}
	case 3:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `,"method":"initialize","params":{"protocolVersion":-1}}`, answer: true, id: id, code: -32602}
	case 4:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `}`, answer: true, id: "null", code: -32600}
	case 5:
		return wireCase{line: rapid.SampledFrom([]string{`{"jsonrpc": "2.0", "id": 1,`, `not json`, "{\"a\":\"\xff\"}"}).Draw(t, "malformed"), answer: true, id: "null", code: -32700}
	case 6:
		return wireCase{line: `{"jsonrpc":"2.0","id":{"nested":1},"method":"initialize","params":{"protocolVersion":1}}`, answer: true, id: "null", code: -32600}
	default:
		method := rapid.SampledFrom([]string{"$/cancel_request", "x-vendor/unknown", "initialize"}).Draw(t, "notification")
		return wireCase{line: `{"jsonrpc":"2.0","method":"` + method + `","params":{"protocolVersion":1}}`}
	}
}

// TestWireAnswersEachLineInOrderWithoutTheDaemon generates a session of
// requests, notifications, invalid requests, and malformed lines, joins them
// with newlines, and feeds the bytes to the adapter in arbitrary pieces,
// empty writes included, split inside lines and across them. Each request gets
// exactly one answer with its own id, in arrival order; a line that names no
// valid id is answered with id null; a notification gets nothing; and none of
// it may connect to the daemon. An editor that fragments its writes, or a bad
// line, must not desynchronize or close the connection.
func TestWireAnswersEachLineInOrderWithoutTheDaemon(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		cases := rapid.SliceOfN(rapid.Custom(drawWireCase), 1, 12).Draw(t, "lines")
		cases = append([]wireCase{{line: `{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":1}}`, answer: true, id: "0"}}, cases...)
		var stream strings.Builder
		for _, c := range cases {
			stream.WriteString(c.line)
			stream.WriteByte('\n')
		}
		data := []byte(stream.String())
		var pieces [][]byte
		for rest := data; len(rest) > 0; {
			n := rapid.IntRange(0, min(len(rest), 40)).Draw(t, "piece")
			pieces = append(pieces, rest[:n])
			rest = rest[n:]
		}
		reader, writer := io.Pipe()
		go func() {
			for _, piece := range pieces {
				_, _ = writer.Write(piece)
			}
			_ = writer.Close()
		}()
		var output bytes.Buffer
		var dialed atomic.Int32
		connect := func(context.Context, string) (Backend, error) {
			dialed.Add(1)
			return nil, io.EOF
		}
		if err := Run(context.Background(), reader, &output, io.Discard, "test", connect); err != nil {
			t.Fatalf("adapter stopped: %v", err)
		}
		if dialed.Load() != 0 {
			t.Fatal("the adapter connected to the daemon")
		}
		var answers []wireCase
		for line := range strings.SplitSeq(strings.TrimSuffix(output.String(), "\n"), "\n") {
			if line == "" {
				continue
			}
			var message struct {
				ID    json.RawMessage `json:"id"`
				Error *struct {
					Code int `json:"code"`
				} `json:"error"`
				Result json.RawMessage `json:"result"`
			}
			if err := json.Unmarshal([]byte(line), &message); err != nil {
				t.Fatalf("output line %q: %v", line, err)
			}
			answer := wireCase{id: string(message.ID)}
			if message.Error != nil {
				answer.code = message.Error.Code
			}
			answers = append(answers, answer)
		}
		var want []wireCase
		for _, c := range cases {
			if c.answer {
				want = append(want, wireCase{id: c.id, code: c.code})
			}
		}
		if len(answers) != len(want) {
			t.Fatalf("got %d answers %v, want %v", len(answers), answers, want)
		}
		for i := range want {
			if answers[i] != want[i] {
				t.Fatalf("answer %d is %+v, want %+v", i, answers[i], want[i])
			}
		}
	})
}
