package acp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"testing"

	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

func chunk(text string) textChunk {
	return textChunk{SessionID: "s", Chunk: chunkOf(updateAgentChunk, "m", text)}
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
				Update struct {
					Content struct {
						Text string `json:"text"`
					} `json:"content"`
				} `json:"update"`
			} `json:"params"`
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

// Whatever mix of messages and notices waits, the notice counts match the
// queue, at most maxQueuedNotices notices wait within maxNoticeBytes, and
// every notice queued or dropped is either still queued, written, or counted
// in the next notice's dropped.
func TestWriterBoundsQueuedNotices(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		writer := newWriter(io.Discard)
		queued, reported, made := 0, 0, 0
		for range rapid.IntRange(1, 300).Draw(t, "steps") {
			switch rapid.IntRange(0, 2).Draw(t, "op") {
			case 0:
				size := rapid.IntRange(0, 64*1024).Draw(t, "size")
				queued++
				made++
				marker, told := fmt.Sprintf("notice %d ", made), 0
				if err := writer.enqueueNotice(func(dropped int) []any {
					told = dropped
					return []any{marker + strings.Repeat("n", size)}
				}); err != nil {
					t.Fatal(err)
				}
				writer.mu.Lock()
				if last := len(writer.queue) - 1; last >= 0 && writer.queue[last].notice && bytes.Contains(writer.queue[last].data, []byte(marker)) {
					reported += told
				}
				writer.mu.Unlock()
			case 1:
				size := rapid.SampledFrom([]int{7, 1024, 2 * 1024 * 1024}).Draw(t, "message")
				writer.mu.Lock()
				full := writer.unsent+size+3 > maxUnsent
				writer.mu.Unlock()
				if full {
					continue
				}
				if _, err := writer.enqueue(strings.Repeat("m", size), false); err != nil {
					t.Fatal(err)
				}
			case 2:
				writer.mu.Lock()
				waiting := len(writer.queue) > 0
				writer.mu.Unlock()
				if !waiting {
					continue
				}
				item, _ := writer.nextItem(t.Context())
				writer.writeItem(item.data)
				if item.notice {
					queued--
				}
			}
			writer.mu.Lock()
			notices, bytes := 0, 0
			for _, item := range writer.queue {
				if item.notice {
					notices++
					bytes += len(item.data)
				}
			}
			if notices != writer.notices || bytes != writer.noticeBytes || notices > maxQueuedNotices || bytes > maxNoticeBytes {
				t.Fatalf("queued %d notices of %d bytes, counted %d of %d", notices, bytes, writer.notices, writer.noticeBytes)
			}
			if queued != notices+reported+writer.dropped {
				t.Fatalf("%d notices: %d queued, %d reported dropped, %d pending", queued, notices, reported, writer.dropped)
			}
			writer.mu.Unlock()
		}
	})
}

// A notice that does not fit beside the output still waiting is dropped, and
// the next notice that fits reports every notice dropped before it.
func TestWriterCountsEveryDroppedNotice(t *testing.T) {
	writer := newWriter(io.Discard)
	if _, err := writer.enqueue(strings.Repeat("x", maxUnsent-100), false); err != nil {
		t.Fatal(err)
	}
	notice := func(dropped int) []any { return []any{strings.Repeat("n", 1000)} }
	for range 5 {
		if err := writer.enqueueNotice(notice); err != nil {
			t.Fatal(err)
		}
	}
	item, _ := writer.nextItem(t.Context())
	if !writer.writeItem(item.data) {
		t.Fatal("the waiting output was not written")
	}
	reported := -1
	if err := writer.enqueueNotice(func(dropped int) []any {
		reported = dropped
		return []any{"notice"}
	}); err != nil {
		t.Fatal(err)
	}
	if reported != 5 {
		t.Fatalf("the notice that fit reported %d dropped, want 5", reported)
	}
}
