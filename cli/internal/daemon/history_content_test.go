// These tests supply malformed content pages that a real daemon will not
// produce, so they can check cursor, entry membership, and byte-offset handling.
package daemon

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

// historyEntryFixture returns a daemon-shaped history entry with the fields
// required by the decoder.
func historyEntryFixture(id, kind string, position int, tool map[string]any, content ...any) map[string]any {
	return map[string]any{
		"id": id, "kind": kind, "phase": nil, "position": position, "created_at": nil,
		"input_id": nil, "turn_id": nil, "content_complete": false,
		"content": content, "tool": tool, "checkpoint_id": nil,
	}
}

func referencePart(entry, field string, bytes int) map[string]any {
	return map[string]any{"kind": "reference", "reference": map[string]any{
		"url": "/sessions/s/history/content?entries=" + entry + ":" + field, "field": field, "bytes": bytes,
	}}
}

func textPart(text string) map[string]any { return map[string]any{"kind": "text", "text": text} }

func pagePart(entry, field string, offset int, text string, complete bool) map[string]any {
	return map[string]any{"entry_id": entry, "field": field, "offset_bytes": offset, "encoding": "utf8", "text": text, "complete": complete}
}

// batchedConnection serves a history page with referenced large fields and
// passes content requests to the test handler.
func batchedConnection(t *testing.T, content http.HandlerFunc) *Connection {
	t.Helper()
	return uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/sessions/s/history":
			image := map[string]any{"mime_type": "image/png", "width": 1, "height": 1, "original_bytes": 3, "reference": map[string]any{"url": "/sessions/s/history/u/image-0", "field": "image-0", "bytes": 3}}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"items": []any{
					historyEntryFixture("u", "user", 1, nil, textPart("inspect this image"), map[string]any{"kind": "image", "image": image}),
					historyEntryFixture("a", "assistant", 2, nil, referencePart("a", "text", 6)),
					historyEntryFixture("b", "tool", 3, map[string]any{"name": "python", "tool_call_id": "c1", "progress_call_id": nil, "status": "completed"}, map[string]any{"kind": "json", "field": "result", "value": `{"status":"ok"}`}, referencePart("b", "arguments", 15)),
				},
				"older": nil, "newer": nil, "high_water": 3,
			})
		case "/sessions/s/history/content":
			content(w, r)
		default:
			t.Errorf("unexpected request %s", r.URL)
			http.NotFound(w, r)
		}
	})
}

// writeBatchPage writes a content page and its optional continuation cursor.
func writeBatchPage(t *testing.T, w http.ResponseWriter, parts []any, next *string) {
	t.Helper()
	var nextVal any
	if next != nil {
		nextVal = *next
	}
	encoded, err := json.Marshal(map[string]any{"parts": parts, "next": nextVal})
	if err != nil {
		t.Error(err)
		return
	}
	_, _ = w.Write(append(encoded, '\n'))
}

func TestHistoryAssistantSpeakerDefaultsAndPreservesNames(t *testing.T) {
	for _, tc := range []struct {
		name    string
		content []any
		want    string
	}{
		{
			name: "ordinary", content: []any{textPart("answer")}, want: "albedo",
		},
		{
			name: "named",
			content: []any{
				textPart("answer"),
				map[string]any{"kind": "json", "field": "speaker", "value": "old persona"},
			},
			want: "old persona",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/sessions/s/history" {
					t.Errorf("unexpected request %s", r.URL)
					http.NotFound(w, r)
					return
				}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"items": []any{historyEntryFixture("a", "assistant", 1, nil, tc.content...)},
					"older": nil, "newer": nil, "high_water": 1,
				})
			})
			page, err := NewChatClient(conn, "s").History(t.Context(), 0, 10)
			if err != nil {
				t.Fatal(err)
			}
			if len(page.Events) != 1 || page.Events[0].Speaker != tc.want {
				t.Fatalf("history speaker = %+v, want %q", page.Events, tc.want)
			}
		})
	}
}

func TestBatchedContentWalkReconstructsAWholePage(t *testing.T) {
	requests := 0
	conn := batchedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		requests++
		if got := r.URL.Query().Get("entries"); got != "a:text,b:arguments" {
			t.Errorf("content request named %q, want the page's referenced entry:field selectors in order", got)
		}
		next := "piece-two"
		switch r.URL.Query().Get("next") {
		case "":
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪", false),
			}, &next)
		case "piece-two":
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 3, "月", true),
				pagePart("b", "arguments", 0, `{"x":1}        `, true),
			}, nil)
		default:
			t.Errorf("repeated content cursor %q", r.URL.Query().Get("next"))
		}
	})
	page, err := NewChatClient(conn, "s").History(t.Context(), 0, 10)
	if err != nil {
		t.Fatal(err)
	}
	if requests != 2 {
		t.Fatalf("a page of two references cost %d content requests, want one walk of two pages", requests)
	}
	if len(page.Events) != 3 {
		t.Fatalf("history produced %d events: %+v", len(page.Events), page.Events)
	}
	if page.Events[0].Type != EventUser || page.Events[0].Text != "inspect this image" || len(page.Events[0].Images) != 1 || page.Events[0].Images[0].Bytes != 3 {
		t.Fatalf("user entry lost its text or image metadata: %+v", page.Events[0])
	}
	if page.Events[1].Type != EventMessage || page.Events[1].Text != "雪月" {
		t.Fatalf("a field split across pages did not rejoin: %+v", page.Events[1])
	}
	tool := page.Events[2]
	if tool.Type != EventTool || tool.ToolName != "python" || tool.ToolStatus != "completed" || tool.ProgressCallID != "c1" || tool.ToolResult != `{"status":"ok"}` || tool.ToolArgs["x"] == nil {
		t.Fatalf("tool result kept a reference instead of its arguments: %+v", tool)
	}
}

func TestBatchedContentWalkRejectsBrokenPages(t *testing.T) {
	for _, scenario := range []struct {
		name    string
		content http.HandlerFunc
	}{
		{"offset", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪", false),
				pagePart("a", "text", 4, "月", true),
				pagePart("b", "arguments", 0, `{"x":1}        `, true),
			}, nil)
		}},
		{"incomplete", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪", false),
				pagePart("b", "arguments", 0, `{"x":1}        `, true),
			}, nil)
		}},
		{"unrequested entry", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪月", true),
				pagePart("elsewhere", "arguments", 0, `{"x":1}        `, true),
			}, nil)
		}},
		{"wrong encoding", func(w http.ResponseWriter, r *http.Request) {
			part := pagePart("a", "text", 0, "雪月", true)
			part["encoding"] = "base64"
			writeBatchPage(t, w, []any{part, pagePart("b", "arguments", 0, `{"x":1}        `, true)}, nil)
		}},
		{"field never served", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{pagePart("a", "text", 0, "雪月", true)}, nil)
		}},
		{"not JSON", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪月", true),
				pagePart("b", "arguments", 0, "not json at all", true),
			}, nil)
		}},
		{"size disagrees with reference", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪月", true),
				pagePart("b", "arguments", 0, `{"x":1}`, true),
			}, nil)
		}},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			conn := batchedConnection(t, scenario.content)
			if _, err := NewChatClient(conn, "s").History(t.Context(), 0, 10); err == nil {
				t.Fatal("broken content page accepted")
			}
		})
	}
}

func TestBatchedContentWalkRefusesAnOversizedPage(t *testing.T) {
	requested := make([]string, contentBatchEntries+1)
	for i := range requested {
		requested[i] = "entry-" + strings.Repeat("x", i)
	}
	conn := batchedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		t.Error("an oversized content request was sent")
		http.Error(w, "unexpected", http.StatusTeapot)
	})
	if _, err := readEntryContents(t.Context(), conn, "s", requested); err == nil {
		t.Fatal("a content walk named more entries than the route takes")
	}
	if _, err := readEntryContents(t.Context(), conn, "s", []string{strings.Repeat("x", contentEntryIDBytes+1)}); err == nil {
		t.Fatal("a content walk named an entry id longer than the route takes")
	}
}
