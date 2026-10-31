// These tests control blocked and partial writes and exercise queue limits
// without relying on pipe buffer sizes in subprocess E2E.
package acp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"testing"
)

func chunk(text string) textChunk {
	return textChunk{SessionID: "s", Kind: "agent_message_chunk", MessageID: "m", Text: text}
}
func TestWriterCoalescingAndBarrier(t *testing.T) {
	var output bytes.Buffer
	writer := newWriter(&output)
	_ = writer.enqueueText(chunk("a"))
	_ = writer.enqueueText(chunk("b"))
	_, _ = writer.enqueue(map[string]any{"id": 1, "result": map[string]any{}}, true)
	_ = writer.enqueueText(chunk("c"))
	barrier := writer.flush()
	go writer.run(t.Context())
	<-barrier
	writer.mu.Lock()
	unsent := writer.unsent
	writer.mu.Unlock()
	if unsent != 0 {
		t.Fatalf("unsent: %d", unsent)
	}
	lines := strings.Split(strings.TrimSpace(output.String()), "\n")
	if len(lines) != 3 || !strings.Contains(lines[0], `"text":"ab"`) || !strings.Contains(lines[1], `"id":1`) || !strings.Contains(lines[2], `"text":"c"`) {
		t.Fatal("coalescing crossed a response boundary: ", output.String())
	}
}
func TestWriterOverflowAndFailure(t *testing.T) {
	writer := newWriter(io.Discard)
	if _, err := writer.enqueue(strings.Repeat("x", maxUnsent), false); err == nil {
		t.Fatal("overflow accepted")
	}
	writer = newWriter(brokenWriter{})
	_, _ = writer.enqueue(map[string]any{"id": 1}, false)
	writer.run(context.Background())
	if !errors.Is(writer.failure(), io.ErrClosedPipe) {
		t.Fatal(writer.failure())
	}
}

type brokenWriter struct{}

func (brokenWriter) Write([]byte) (int, error) { return 0, io.ErrClosedPipe }

func TestWriterCountsInFlightRemainder(t *testing.T) {
	output := &partialWriter{entered: make(chan struct{}), release: make(chan struct{})}
	writer := newWriter(output)
	_, _ = writer.enqueue("abcdef", false)
	initial := writer.unsent
	go writer.run(t.Context())
	<-output.entered
	writer.mu.Lock()
	remaining := writer.unsent
	writer.mu.Unlock()
	if remaining != initial-2 {
		t.Fatalf("in-flight bytes: %d, wanted %d", remaining, initial-2)
	}
	if _, err := writer.enqueue(strings.Repeat("x", maxUnsent-remaining), false); err == nil {
		t.Fatal("in-flight remainder omitted from limit")
	}
	close(output.release)
	<-writer.done
}

type partialWriter struct {
	entered, release chan struct{}
	calls            int
}

func (w *partialWriter) Write(data []byte) (int, error) {
	w.calls++
	if w.calls == 1 {
		return 2, nil
	}
	close(w.entered)
	<-w.release
	return len(data), nil
}

func TestWriterBoundsCoalescingOfEscapedText(t *testing.T) {
	var output bytes.Buffer
	writer := newWriter(&output)
	piece := "\"\\\x00雪"
	for range 4096 {
		if err := writer.enqueueText(chunk(piece)); err != nil {
			t.Fatal(err)
		}
	}
	barrier := writer.flush()
	go writer.run(t.Context())
	<-barrier
	decoder := json.NewDecoder(&output)
	var offset int64
	var joined strings.Builder
	for {
		var message struct {
			Params struct {
				Update struct{ Content struct{ Text string } }
			}
		}
		if err := decoder.Decode(&message); err == io.EOF {
			break
		} else if err != nil {
			t.Fatal(err)
		}
		if decoder.InputOffset()-offset+1 > maxCoalescedBytes {
			t.Fatal("oversized coalesced output record")
		}
		offset = decoder.InputOffset() + 1
		joined.WriteString(message.Params.Update.Content.Text)
	}
	if joined.String() != strings.Repeat(piece, 4096) {
		t.Fatal("coalescing changed text")
	}
}
