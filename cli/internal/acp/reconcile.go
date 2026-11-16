package acp

import (
	"bytes"
	"crypto/sha256"
	"hash"
	"strings"
	"unicode/utf8"

	"albedo/cli/internal/daemon"
)

// reconciler owns the bounded identity metadata that lets a live stream and
// durable history replay produce one ordered ACP transcript.
type reconciler struct {
	live       map[string]*streamedPrefix
	boundaries map[string]int64
	withheld   map[string]bool
	durable    map[string]bool
	tools      map[string]toolState
}

func newReconciler() reconciler {
	return reconciler{
		live:       map[string]*streamedPrefix{},
		boundaries: map[string]int64{},
		withheld:   map[string]bool{},
		durable:    map[string]bool{},
		tools:      map[string]toolState{},
	}
}

// Reconciliation keeps bounded identity metadata and output digests, not text.
const maxReconciliationEntries = 4096
const maxReconciliationIDBytes = 1024

type streamedPrefix struct {
	digest hash.Hash
	bytes  int
}

func appendPrefix(prefix *streamedPrefix, text string) *streamedPrefix {
	if prefix == nil {
		prefix = &streamedPrefix{digest: sha256.New()}
	}
	_, _ = prefix.digest.Write([]byte(text))
	prefix.bytes += len(text)
	return prefix
}

type toolState uint8

const (
	toolUnseen toolState = iota
	toolAnnounced
	toolCompleted
)

func (s *session) chunk(kind, id, text string) {
	if text == "" {
		return
	}
	if err := s.adapter.writer.enqueueText(textChunk{SessionID: s.id, Kind: kind, MessageID: id, Text: text}); err != nil {
		s.adapter.cancel()
	}
}

func (s *session) announceTool(id, name, title string) {
	if id == "" || len(id) > maxReconciliationIDBytes {
		s.fail("observation_uncertain", "Missing tool progress identity")
		return
	}
	if s.tools[id] != toolUnseen {
		return
	}
	if title == "" {
		title = name
	}
	s.tools[id] = toolAnnounced
	update := map[string]any{"sessionUpdate": "tool_call", "toolCallId": id, "title": title, "kind": "other", "status": "in_progress"}
	if name != "" {
		update["name"] = name
	}
	s.update(update)
}

// The result may belong to both load replay and the following live cursor.
func (s *session) finishTool(event daemon.StreamEvent) {
	if s.tools[event.ProgressCallID] == toolCompleted {
		return
	}
	s.announceTool(event.ProgressCallID, event.ToolName, "")
	if s.observation == uncertain {
		return
	}
	s.tools[event.ProgressCallID] = toolCompleted
	s.update(toolDisplay(event))
}

func (s *session) update(update map[string]any) {
	if _, err := s.adapter.writer.enqueue(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"sessionId": s.id, "update": update}}, false); err != nil {
		s.adapter.cancel()
	}
}

func (s *session) durableMessage(event daemon.StreamEvent) {
	id := event.MessageID
	if id == "" {
		id = event.EntryID
	}
	if id == "" {
		s.fail("observation_uncertain", "Missing durable message identity")
		return
	}
	if s.durable[id] {
		return
	}
	offset := 0
	var unsent strings.Builder
	for _, liveID := range event.ReplacesLiveIDs {
		start := offset
		boundary, hasBoundary := s.boundaries[liveID]
		prefix, hasLive := s.live[liveID]
		if !hasBoundary && !hasLive {
			s.fail("observation_uncertain", "Durable replacement names unknown live output")
			return
		}
		if boundary < 0 || boundary > int64(len(event.Text)-offset) {
			s.fail("observation_uncertain", "Invalid output boundary")
			return
		}
		offset += int(boundary)
		if !utf8.ValidString(event.Text[offset:]) {
			s.fail("observation_uncertain", "Invalid output boundary")
			return
		}
		if hasLive {
			if prefix.bytes > len(event.Text)-offset {
				s.fail("observation_uncertain", "Durable text does not extend streamed output")
				return
			}
			sum := sha256.Sum256([]byte(event.Text[offset : offset+prefix.bytes]))
			if !bytes.Equal(sum[:], prefix.digest.Sum(nil)) {
				s.fail("observation_uncertain", "Durable text does not extend streamed output")
				return
			}
			offset += prefix.bytes
		}

		if s.withheld[liveID] {
			unsent.WriteString(event.Text[start:offset])
		}
	}
	s.durable[id] = true
	kind := "agent_message_chunk"
	if event.Type == daemon.EventThinking {
		kind = "agent_thought_chunk"
	}
	unsent.WriteString(event.Text[offset:])
	s.chunk(kind, id, unsent.String())
	for _, liveID := range event.ReplacesLiveIDs {
		delete(s.live, liveID)
		delete(s.boundaries, liveID)
		delete(s.withheld, liveID)
	}
}

// A reset at the exact observed cursor can be checked without replaying any
// snapshot content. A gap or generation change cannot prove duplicate-free output.
func (s *session) reconcileReset(snapshot *daemon.Session) bool {
	if snapshot == nil || snapshot.Cursor == nil || *snapshot.Cursor != s.cursor {
		return false
	}
	if s.turn != "" && (snapshot.Status.RunID == nil || *snapshot.Status.RunID != s.turn) {
		return false
	}
	expected := map[string]int64{}
	for id, prefix := range s.live {
		expected[id] = int64(prefix.bytes) + s.boundaries[id]
	}
	for id, boundary := range s.boundaries {
		if _, exists := expected[id]; !exists {
			expected[id] = boundary
		}
	}
	outputs := snapshot.OutputBoundaries()
	if len(outputs) != len(expected) {
		return false
	}
	for _, output := range outputs {
		count, exists := expected[output.LiveID]
		if !exists || count != output.UTF8Bytes {
			return false
		}
	}
	return true
}

func (s *session) clearReconciliation() {
	clear(s.live)
	clear(s.boundaries)
	clear(s.withheld)
	clear(s.tools)
	clear(s.durable)
}

func (s *session) limitReconciliation() {
	if s.observation != uncertain && len(s.live)+len(s.boundaries)+len(s.withheld)+len(s.tools)+len(s.durable) > maxReconciliationEntries {
		s.fail("observation_uncertain", "Output reconciliation exceeds its identity limit; resume required")
	}
}
