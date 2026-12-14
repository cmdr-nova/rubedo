package acp

import (
	"bytes"
	"crypto/sha256"
	"hash"
	"strings"
	"unicode/utf8"

	"albedo/cli/internal/daemon"

	sdk "github.com/coder/acp-go-sdk"
)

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

const (
	maxReconciliationEntries = 4096
	maxReconciliationIDBytes = 1024
)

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

func settled(status string) bool {
	return sdk.ToolCallStatus(status) == sdk.ToolCallStatusCompleted || sdk.ToolCallStatus(status) == sdk.ToolCallStatusFailed
}

func (s *session) chunk(kind updateKind, id, text string) {
	if text == "" {
		return
	}
	if s.v2 {
		if s.seenMessages == nil {
			s.seenMessages = make(map[string]bool)
		}
		if !s.seenMessages[id] {
			s.seenMessages[id] = true
			s.update(startedMessage(kind, id))
		}
	}
	s.sendChunk(kind, id, text)
}

// startedMessage opens message id in v2, which sends a message before its
// chunks.
func startedMessage(kind updateKind, id string) map[string]any {
	return map[string]any{"sessionUpdate": strings.TrimSuffix(string(kind), "_chunk"), "messageId": id, "content": []any{}}
}

func (s *session) sendChunk(kind updateKind, id, text string) {
	if err := s.adapter.writer.enqueueText(textChunk{SessionID: s.id, Chunk: chunkOf(kind, id, text)}); err != nil {
		s.adapter.cancel()
	}
}

func (s *session) announceTool(id, name, title string) {
	if id == "" || len(id) > maxReconciliationIDBytes {
		s.fail("Missing tool progress identity")
		return
	}
	if s.tools[id] != toolUnseen {
		return
	}
	if title == "" {
		title = name
	}
	s.tools[id] = toolAnnounced
	s.update(announcedTool(id, title, name))
}

func (s *session) finishTool(event daemon.StreamEvent) {
	if s.tools[event.ProgressCallID] == toolCompleted {
		return
	}
	s.announceTool(event.ProgressCallID, event.ToolName, "")
	if s.observation == lost {
		return
	}
	s.tools[event.ProgressCallID] = toolCompleted
	s.update(toolDisplay(event))
}

func (s *session) update(update any) {
	if s.v2 {
		switch u := update.(type) {
		case toolCall:
			update = s.v2Tool(u)
		case configOptionsUpdate:
			update = map[string]any{"sessionUpdate": updateConfigChange, "configOptions": s.wireOptions(u.Options)}
		case sdk.SessionAvailableCommandsUpdate:
			commands := make([]map[string]any, 0, len(u.AvailableCommands))
			for _, c := range u.AvailableCommands {
				// Local commands have no durable user-message receipt.
				if c.Name == compactCommand || c.Name == mcpSignInCommand || c.Name == mcpSignOutCommand {
					continue
				}
				commands = append(commands, map[string]any{"type": "command", "name": c.Name, "description": c.Description})
			}
			update = map[string]any{"sessionUpdate": updateCommands, "availableCommands": commands}
		}
	}
	if _, err := s.adapter.writer.enqueue(s.updateMessage(update), false); err != nil {
		s.adapter.cancel()
	}
}

func (s *session) updateMessage(update any) map[string]any {
	return map[string]any{"jsonrpc": "2.0", "method": sdk.ClientMethodSessionUpdate, "params": map[string]any{"sessionId": s.id, "update": update}}
}

func (s *session) durableMessage(event daemon.StreamEvent) {
	id := durableMessageID(event)
	if id == "" {
		s.fail("Missing durable message identity")
		return
	}
	if s.durable[id] {
		return
	}
	offset := 0
	var unsent strings.Builder
	for _, liveID := range event.ReplacesLiveIDs {
		nextOffset, ok := s.reconcileReplacedLive(event.Text, liveID, offset, &unsent)
		if !ok {
			return
		}
		offset = nextOffset
	}
	s.durable[id] = true
	kind := updateAgentChunk
	if event.Type == daemon.EventThinking {
		kind = updateThoughtChunk
	}
	unsent.WriteString(event.Text[offset:])
	s.chunk(kind, id, unsent.String())
	s.deleteLiveEntries(event.ReplacesLiveIDs)
}

func durableMessageID(event daemon.StreamEvent) string {
	if event.MessageID != "" {
		return event.MessageID
	}
	return event.EntryID
}

func (s *session) reconcileReplacedLive(text, liveID string, offset int, unsent *strings.Builder) (int, bool) {
	start := offset
	boundary, hasBoundary := s.boundaries[liveID]
	prefix, hasLive := s.live[liveID]
	if !hasBoundary && !hasLive {
		s.fail("Durable replacement names unknown live output")
		return 0, false
	}
	if boundary < 0 || boundary > int64(len(text)-offset) {
		s.fail("Invalid output boundary")
		return 0, false
	}
	offset += int(boundary)
	if !utf8.ValidString(text[offset:]) {
		s.fail("Invalid output boundary")
		return 0, false
	}
	if hasLive {
		nextOffset, ok := s.matchStreamedPrefix(text, offset, prefix)
		if !ok {
			return 0, false
		}
		offset = nextOffset
	}
	if s.withheld[liveID] {
		unsent.WriteString(text[start:offset])
	}
	return offset, true
}

func (s *session) matchStreamedPrefix(text string, offset int, prefix *streamedPrefix) (int, bool) {
	if prefix.bytes > len(text)-offset {
		s.fail("Durable text does not extend streamed output")
		return 0, false
	}
	sum := sha256.Sum256([]byte(text[offset : offset+prefix.bytes]))
	if !bytes.Equal(sum[:], prefix.digest.Sum(nil)) {
		s.fail("Durable text does not extend streamed output")
		return 0, false
	}
	return offset + prefix.bytes, true
}

func (s *session) deleteLiveEntries(liveIDs []string) {
	for _, liveID := range liveIDs {
		delete(s.live, liveID)
		delete(s.boundaries, liveID)
		delete(s.withheld, liveID)
	}
}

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
	clear(s.seenMessages)
	clear(s.live)
	clear(s.boundaries)
	clear(s.withheld)
	clear(s.tools)
	clear(s.durable)
}

func (s *session) limitReconciliation() {
	if s.observation != lost && len(s.seenMessages)+len(s.live)+len(s.boundaries)+len(s.withheld)+len(s.tools)+len(s.durable) > maxReconciliationEntries {
		s.fail("Output reconciliation exceeds its identity limit; resume required")
	}
}
