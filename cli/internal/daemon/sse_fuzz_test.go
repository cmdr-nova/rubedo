package daemon

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"net/http"
	"testing"
	"unicode/utf8"
)

const sseFrameLimit = 1048577

// fuzzChunkReader delivers raw bytes in fixed-size chunks and optionally fails
// with errAfter once failAt bytes have been read.
type fuzzChunkReader struct {
	data      []byte
	pos       int
	chunkSize int
	failAt    int // < 0 disables injected failure
	errAfter  error
}

func (r *fuzzChunkReader) Read(p []byte) (int, error) {
	if r.failAt >= 0 && r.pos >= r.failAt {
		return 0, r.errAfter
	}
	if r.pos >= len(r.data) {
		return 0, io.EOF
	}
	limit := len(p)
	if r.chunkSize > 0 && r.chunkSize < limit {
		limit = r.chunkSize
	}
	if r.failAt >= 0 {
		remaining := r.failAt - r.pos
		if remaining < limit {
			limit = remaining
		}
		if limit == 0 {
			return 0, r.errAfter
		}
	}
	n := copy(p[:limit], r.data[r.pos:])
	r.pos += n
	return n, nil
}

func scanAllSSE(ctx context.Context, r io.Reader, lineCap int) ([][]byte, error) {
	scanner := bufio.NewScanner(r)
	initial := min(64*1024, lineCap)
	scanner.Buffer(make([]byte, initial), lineCap)
	var frames [][]byte
	err := scanSSEFrames(ctx, scanner, func(payload []byte) error {
		frames = append(frames, bytes.Clone(payload))
		return nil
	})
	return frames, err
}

func classifyScanErr(err error) string {
	switch {
	case err == nil:
		return "ok"
	case errors.Is(err, io.ErrUnexpectedEOF):
		return "unexpected_eof"
	case errors.Is(err, bufio.ErrTooLong):
		return "too_long"
	case errors.Is(err, context.Canceled):
		return "canceled"
	default:
		if se, ok := errors.AsType[*StreamError](err); ok {
			switch se.Kind {
			case StreamProtocol:
				return "stream_protocol"
			case StreamTransient:
				return "stream_transient"
			case StreamTerminal:
				return "stream_terminal"
			}
		}
		return "other:" + err.Error()
	}
}

// FuzzScanSSEFrames fuzzes scanSSEFrames across malformed UTF-8, multiline data
// frames, CRLF/LF/CR endings, comments and ignored SSE fields, line limits,
// arbitrary chunk splits, and mid-stream cancellation.
func FuzzScanSSEFrames(f *testing.F) {
	f.Add([]byte(""), uint8(0), uint16(0), int16(-1))
	f.Add([]byte("\n\n\r\n\r\n"), uint8(1), uint16(0), int16(-1))
	f.Add([]byte("data: {\"generation\":\"abcdefghijklmnopqrstuv\",\"cursor\":0,\"events\":[]}\n\n"), uint8(1), uint16(0), int16(-1))
	f.Add([]byte("data: line1\r\ndata: line2\r\n\r\n"), uint8(2), uint16(0), int16(-1))
	f.Add([]byte(":keepalive\nevent: message\nid: 7\nretry: 1000\ndata:  leading-space\ndata:\ndata\n\n"), uint8(3), uint16(0), int16(-1))
	f.Add([]byte("data: \xff\xfe\n\n"), uint8(1), uint16(0), int16(-1))
	f.Add([]byte("data: trailing-without-blank-line"), uint8(1), uint16(0), int16(-1))
	f.Add([]byte("data: trailing-with-single-newline\n"), uint8(2), uint16(0), int16(-1))
	f.Add([]byte("data: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n\n"), uint8(5), uint16(32), int16(-1))
	f.Add([]byte("data: first\n\ndata: second\n\n"), uint8(2), uint16(0), int16(10))
	f.Add([]byte("data: cancel-at-zero\n\n"), uint8(1), uint16(0), int16(0))
	f.Add([]byte("\xef\xbb\xbfdata: bom\r\ndata: \x00null\r\r\n\n"), uint8(1), uint16(0), int16(-1))
	f.Add(bytes.Repeat([]byte("data: x\n"), 256), uint8(7), uint16(0), int16(-1))

	f.Fuzz(func(t *testing.T, raw []byte, chunkSize uint8, maxLine uint16, cancelAt int16) {
		if len(raw) > 64*1024 {
			return
		}
		lineCap := sseFrameLimit
		if maxLine > 0 {
			lineCap = max(16, int(maxLine))
		}

		ctx := context.Background()
		wantFrames, wantErr := scanAllSSE(ctx, bytes.NewReader(raw), lineCap)
		gotFrames, gotErr := scanAllSSE(ctx, &fuzzChunkReader{
			data:      raw,
			chunkSize: int(chunkSize),
			failAt:    -1,
		}, lineCap)

		if classifyScanErr(wantErr) != classifyScanErr(gotErr) {
			t.Fatalf("chunked error mismatch: full=%v (%s) chunked=%v (%s)", wantErr, classifyScanErr(wantErr), gotErr, classifyScanErr(gotErr))
		}
		if len(gotFrames) != len(wantFrames) {
			t.Fatalf("frame count mismatch: full=%d chunked=%d", len(wantFrames), len(gotFrames))
		}
		for i := range wantFrames {
			if !bytes.Equal(gotFrames[i], wantFrames[i]) {
				t.Fatalf("frame %d mismatch: full=%q chunked=%q", i, wantFrames[i], gotFrames[i])
			}
			if !utf8.Valid(gotFrames[i]) {
				t.Fatalf("frame %d is not valid UTF-8: %q", i, gotFrames[i])
			}
			if len(gotFrames[i]) >= sseFrameLimit {
				t.Fatalf("frame %d length %d exceeds limit %d", i, len(gotFrames[i]), sseFrameLimit)
			}
			// Feed every decoded SSE payload through the batch and event decoders.
			checkDecodedPayload(t, gotFrames[i])
		}

		// Mid-stream reader failure must stop cleanly without panicking.
		if cancelAt >= 0 {
			cancelFrames, cancelErr := scanAllSSE(ctx, &fuzzChunkReader{
				data:      raw,
				chunkSize: int(chunkSize),
				failAt:    int(cancelAt),
				errAfter:  context.Canceled,
			}, lineCap)
			for i, frame := range cancelFrames {
				if !utf8.Valid(frame) {
					t.Fatalf("canceled frame %d is not valid UTF-8", i)
				}
				if len(frame) >= sseFrameLimit {
					t.Fatalf("canceled frame %d length %d exceeds limit", i, len(frame))
				}
			}
			if cancelErr != nil {
				switch classifyScanErr(cancelErr) {
				case "canceled", "too_long", "unexpected_eof", "stream_protocol":
				default:
					t.Fatalf("unexpected error on canceled stream: %v", cancelErr)
				}
			} else if int(cancelAt) <= len(raw) {
				t.Fatalf("expected error when cancelAt=%d <= len(raw)=%d", cancelAt, len(raw))
			}
		}

		// Pre-canceled context must never deliver a frame once the first line scans.
		canceledCtx, cancel := context.WithCancel(ctx)
		cancel()
		frames, err := scanAllSSE(canceledCtx, bytes.NewReader(raw), lineCap)
		if len(frames) != 0 {
			t.Fatalf("pre-canceled context delivered %d frames", len(frames))
		}
		if err != nil && !errors.Is(err, context.Canceled) && !errors.Is(err, bufio.ErrTooLong) {
			t.Fatalf("pre-canceled context returned unexpected error: %v", err)
		}
	})
}

func checkDecodedPayload(t *testing.T, payload []byte) {
	t.Helper()
	checkChatEventInvariants(t, payload)
	checkAgentEventInvariants(t, payload)

	client := &ChatClient{
		agentID:         "test",
		afterSeq:        1,
		afterGeneration: generationA,
	}
	_ = client.handleStreamBatch(context.Background(), payload, nil, func(StreamEvent) error { return nil })
}

// FuzzHandleStreamBatch fuzzes ChatClient.handleStreamBatch directly to check
// atomicity (failed batches never mutate cursor/generation/progress or deliver
// events), progress bounds, failure batch classification, and panic safety.
func FuzzHandleStreamBatch(f *testing.F) {
	seeds := []string{
		``,
		`null`,
		`[]`,
		`{}`,
		`{"generation":"` + generationA + `","cursor":1,"events":[]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"tool_progress","sequence":2,"data":{"progress":{"call_id":"c1","name":"run","phase":"running"}}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"tool_progress","sequence":2,"data":{"progress":null}}]}`,
		`{"generation":"` + generationA + `","cursor":3,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}},{"type":"invalidate","sequence":3,"data":{"kind":"session","url":"/sessions/test"}}]}`,
		`{"generation":"` + generationA + `","cursor":3,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}},{"type":"invalidate","sequence":3,"data":{"kind":"bad","url":"//evil"}}]}`,
		`{"generation":"` + generationA + `","cursor":99,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"daemon_stopping","detail":"bye"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"history_unavailable","detail":"gone"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"","detail":"empty"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"daemon_stopping","detail":"bye"}},{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"extra"}}]}`,
		`{"generation":"short","cursor":2,"events":[]}`,
		`{"generation":"` + generationB + `","cursor":2,"events":[]}`,
		`{"generation":"` + generationA + `","cursor":-1,"events":[]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":null}`,
		`{"generation":"` + generationA + `","cursor":2,"snapshot":{},"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}]}`,
		`{"generation":"` + generationA + `","cursor":0,"snapshot":null,"events":[{"type":"reset","data":{"reason":"initial"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"error","sequence":2,"data":{"run_id":"r1","code":"history_publication_failed","message":"retry"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"future_unknown","sequence":2,"data":{"any":123}}]}`,
	}
	for _, s := range seeds {
		f.Add([]byte(s), false)
		f.Add([]byte(s), true)
	}
	snapshot := canonicalSession("test", generationA, 0)
	snapshot["current_progress"] = []any{canonicalProgress("progress-a")}
	resetBatch, err := json.Marshal(map[string]any{
		"generation": generationA,
		"cursor":     1,
		"snapshot":   snapshot,
		"events": []any{
			map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}},
			canonicalText(1, "hello"),
		},
	})
	if err != nil {
		f.Fatal(err)
	}
	f.Add(resetBatch, true)
	f.Add(resetBatch, false)

	f.Fuzz(func(t *testing.T, payload []byte, fresh bool) {
		if len(payload) > 64*1024 {
			return
		}
		client := &ChatClient{agentID: "test", afterSeq: -1}
		if !fresh {
			client.afterSeq = 1
			client.afterGeneration = generationA
			client.progressCallIDs = map[string]struct{}{"existing": {}}
		}
		prevSeq := client.afterSeq
		prevGen := client.afterGeneration
		prevProgress := maps.Clone(client.progressCallIDs)

		delivered := 0
		consumed := 0
		err := client.handleStreamBatch(
			context.Background(),
			payload,
			func() { consumed++ },
			func(StreamEvent) error {
				delivered++
				return nil
			},
		)
		if err != nil {
			if _, ok := errors.AsType[*StreamError](err); !ok {
				t.Fatalf("handleStreamBatch returned non-StreamError %T: %v", err, err)
			}
			if delivered != 0 {
				t.Fatalf("failed batch delivered %d events before failing: %v", delivered, err)
			}
			if consumed != 0 {
				t.Fatalf("failed batch called onBatchConsumed %d times: %v", consumed, err)
			}
			// History publication failures intentionally call ResetStream(); all
			// other failures must preserve the prior cursor and progress state.
			var apiErr *APIError
			if !errors.As(err, &apiErr) || (apiErr.Code != "history_publication_failed" && apiErr.StatusCode != http.StatusNotFound && apiErr.StatusCode != http.StatusGone) {
				if client.afterSeq != prevSeq || client.afterGeneration != prevGen {
					t.Fatalf("failed batch mutated cursor: got (%d, %q), want (%d, %q), err=%v",
						client.afterSeq, client.afterGeneration, prevSeq, prevGen, err)
				}
				if !maps.Equal(client.progressCallIDs, prevProgress) {
					t.Fatalf("failed batch mutated progressCallIDs: got %v, want %v", client.progressCallIDs, prevProgress)
				}
			}
			return
		}

		if consumed != 1 {
			t.Fatalf("successful batch called onBatchConsumed %d times, want 1", consumed)
		}
		if !validGeneration(client.afterGeneration) {
			t.Fatalf("successful batch committed invalid generation %q", client.afterGeneration)
		}
		if client.afterSeq < 0 {
			t.Fatalf("successful batch committed negative cursor %d", client.afterSeq)
		}
		if len(client.progressCallIDs) > maxActiveToolProgress {
			t.Fatalf("successful batch exceeded maxActiveToolProgress: %d", len(client.progressCallIDs))
		}
	})
}

// FuzzSSEFrameLimitBoundary verifies that scanSSEFrames enforces the exact
// 1048577-byte frame limit without panicking on oversized multiline inputs.
func FuzzSSEFrameLimitBoundary(f *testing.F) {
	f.Add(uint16(1), uint16(16), uint8(0))
	f.Add(uint16(64), uint16(1024), uint8(1))
	f.Add(uint16(1024), uint16(1025), uint8(2))

	f.Fuzz(func(t *testing.T, lines, lineLen uint16, ending uint8) {
		nLines := int(lines%2050) + 1
		width := int(lineLen%1025) + 1
		if nLines*width > sseFrameLimit+4096 {
			nLines = (sseFrameLimit+4096)/width + 1
		}
		sep := "\n"
		if ending%2 == 1 {
			sep = "\r\n"
		}
		var buf bytes.Buffer
		chunk := bytes.Repeat([]byte{'a'}, width)
		for range nLines {
			buf.WriteString("data: ")
			buf.Write(chunk)
			buf.WriteString(sep)
		}
		buf.WriteString(sep)

		expectedPayloadLen := nLines*(width+1) - 1
		frames, err := scanAllSSE(context.Background(), bytes.NewReader(buf.Bytes()), sseFrameLimit)
		if expectedPayloadLen+1 > sseFrameLimit {
			se, ok := errors.AsType[*StreamError](err)
			if !ok || se.Kind != StreamProtocol {
				t.Fatalf("oversized frame (%d bytes) expected StreamProtocol error, got %v", expectedPayloadLen, err)
			}
			if len(frames) != 0 {
				t.Fatalf("oversized frame delivered %d frames", len(frames))
			}
			return
		}
		if err != nil {
			t.Fatalf("within-limit frame (%d bytes) failed: %v", expectedPayloadLen, err)
		}
		if len(frames) != 1 {
			t.Fatalf("got %d frames, want 1 frame of len %d", len(frames), expectedPayloadLen)
		}
		if len(frames[0]) != expectedPayloadLen {
			t.Fatalf("got frame len %d, want %d", len(frames[0]), expectedPayloadLen)
		}
	})
}
