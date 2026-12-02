package tui

import (
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/tuishots"
)

const shotReply = `the footer was showing counts you can already see, so it now says when the daemon last polled.

## what changed

- ` + "`counts()`" + ` is gone; ` + "`polled()`" + ` takes the newest reading
- under a minute it reads **polled just now**

` + "```go" + `
func (m QuotaModel) polled() string {
	return "polled " + quotaSpan(age) + " ago"
}
` + "```" + `

the screen does not tick, so the age is as of the fetch.`

func init() {
	tuishots.Register("chat",
		tuishots.State{Name: "transcript", View: func(w, h int) string {
			return renderTranscriptShot(w, h, nil, shotConversation()...)
		}},
		tuishots.State{Name: "assistant-name", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.Flags.AssistantName = "Luna"
				m.rebuildSettledLines()
				m.refreshViewportContent()
			})
		}},
		tuishots.State{Name: "transcript-glances", View: func(w, h int) string {
			return renderTranscriptShot(w, h, shotGlances(), shotConversation()...)
		}},
		tuishots.State{Name: "transcript-notes", View: func(w, h int) string {
			return renderTranscriptShot(w, h, nil,
				HistoryEntry{Kind: EntryUser, Speaker: "You", Text: "fan the review out to three children", Timestamp: 1},
				HistoryEntry{Kind: EntryCompacted, Strategy: "rolling", Evicted: 42, Timestamp: 2},
				HistoryEntry{Kind: EntryUser, MailKind: "letter", Speaker: "scout", Text: "done: 4 findings in /tmp/review/scout.md", Timestamp: 3},
				HistoryEntry{Kind: EntryNote, Text: "dawn changed work item 12 to done", Timestamp: 4},
				HistoryEntry{Kind: EntryNote, Text: "job finished on valefar (exit_code=101, 48.3s): /usr/bin/cargo test --workspace --no-fail-fast", Timestamp: 4},
				HistoryEntry{Kind: EntryNote, Text: "job finished (exit_code=0, ran 0.7s): make lint\ncell finished (status=ok, ran 31.5s): await build_all()", Timestamp: 4},
				HistoryEntry{Kind: EntryError, Text: "provider returned 529: overloaded", Timestamp: 5},
				HistoryEntry{Kind: EntryTurnEnd, Mood: moodFailed, ElapsedMs: 8200, Tools: 2, Timestamp: 6},
				HistoryEntry{Kind: EntryUser, Speaker: "You", Text: "stop", Timestamp: 7},
				HistoryEntry{Kind: EntryTurnEnd, Mood: moodStopped, ElapsedMs: 900, Timestamp: 8},
			)
		}},
		tuishots.State{Name: "honcho-verbose", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.Flags.Tools = true
				m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventNote, Origin: "honcho", Text: "## Explicit Observations\nPrefers narrow diffs."})
				m.rebuildSettledLines()
				m.refreshViewportContent()
			})
		}},
		tuishots.State{Name: "transcript-skills", View: func(w, h int) string {
			glances := append([]PageGlance{{Title: "skills", Rows: []PageRow{
				{ID: "research", Text: "research", Badge: "built-in", Tone: ToneMuted},
				{ID: "gleam-design", Text: "gleam-design", Badge: "workspace", Tone: ToneMuted},
			}}}, shotGlances()[:1]...)
			return renderTranscriptShot(w, h, glances, shotSkillConversation()...)
		}},
		tuishots.State{Name: "transcript-skill-only", View: func(w, h int) string {
			return renderTranscriptShot(w, h, nil, shotSkillConversation()[0], HistoryEntry{
				Kind: EntryTool, ToolName: "python", ToolTitle: "load the complexity review skill", ToolArgs: map[string]any{"code": "# load the complexity review skill\nprint(1)"}, ToolResult: `{"status":"ok","output":"ok"}`, Timestamp: 2,
				ToolTrace: &daemon.ToolTrace{Activities: []daemon.ToolActivity{{Kind: "skill", Target: "complexity-review", Skill: &daemon.SkillActivity{Scope: "built-in", Source: "/nix/store/albedo/priv/skills/complexity-review/SKILL.md"}}}},
			})
		}},
		tuishots.State{Name: "empty", View: func(w, h int) string {
			return renderTranscriptShot(w, h, nil)
		}},
		tuishots.State{Name: "running-transcript", View: func(w, h int) string {
			return renderChatShot(w, h, shotRunning)
		}},
		tuishots.State{Name: "queued", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				shotRunning(m)
				m.pendingUsers = []PendingUserTurn{
					{OperationID: "op-1", Text: "and check the narrow layout", At: 7, Queued: true},
					{OperationID: "op-2", Text: "then commit it", At: 8, Queued: true},
				}
			})
		}},
		tuishots.State{Name: "stopped-restored", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.TextArea.SetValue("and the narrow one too")
				m.pendingUsers = []PendingUserTurn{
					{OperationID: "op-1", Text: "and check the narrow layout", Queued: true},
					{OperationID: "op-2", Text: "then commit it", Queued: true},
				}
				m.restoreCancelled([]string{"op-1", "op-2"})
			})
		}},
		tuishots.State{Name: "composer-multiline", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.TextArea.SetValue("make the footer say when it polled\n\n- keep the counts out\n- under a minute, say just now")
			})
		}},
		tuishots.State{Name: "image-attached", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				image := daemon.ImageAttachment{MimeType: "image/png", Width: 1280, Height: 720}
				m.TextArea.SetValue("why does the footer wrap here " + m.Images.add(pastedImage{ImageAttachment: image}))
			})
		}},
		tuishots.State{Name: "clip-attached", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				image := daemon.ImageAttachment{MimeType: "image/png", Width: 1280, Height: 720}
				clip := daemon.ImageAttachment{MimeType: "audio/mpeg"}
				m.TextArea.SetValue("does the hum start before the click " + m.Images.add(pastedImage{ImageAttachment: image}) + " " + m.Images.add(pastedImage{ImageAttachment: clip}))
			})
		}},
		tuishots.State{Name: "paste-refused", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.TextArea.SetValue("what is in this recording ")
				m.AddError("Could not paste: notes.txt is not a picture or clip albedo reads")
			})
		}},
		tuishots.State{Name: "notice", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.AddNotice("Recovered the created session 01a172c2")
			})
		}},
	)
}

// shotRunning starts a second turn after the conversation, with a cell running.
func shotRunning(m *ChatModel) {
	m.Status = daemon.AgentStatus{Phase: &phaseTool, Running: true}
	m.appendSettledEntry(HistoryEntry{Kind: EntryUser, Speaker: "You", Text: "now make it tick once a minute", Timestamp: 7})
	m.progressAt = 7007
	m.transcript.turn = newOpenTurn(7)
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventToolProgress, Progress: &daemon.ToolProgress{
		CallID: "p1", Name: "python", Phase: "running", Title: "vet and test the tui package",
		Code: &daemon.ToolCodePreview{Text: "# vet and test the tui package\nprint(1)"},
	}})
}

// renderChatShot is the conversation with setup applied after it, laid out
// again for whatever setup put in the chrome.
func renderChatShot(width, height int, setup func(*ChatModel)) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Status.Idle = true
	m.SetSize(width, height)
	for _, entry := range shotConversation() {
		m.appendSettledEntry(entry)
	}
	setup(&m)
	m.SetSize(width, height)
	return m.View()
}

func shotConversation() []HistoryEntry {
	return []HistoryEntry{
		{Kind: EntryUser, Speaker: "You", Text: "what should the quota footer say instead of the counts?", Timestamp: 1},
		{Kind: EntryThinking, Text: "the counts repeat what the rows show; freshness is what you cannot see", ElapsedMs: 4200, Timestamp: 2},
		{Kind: EntryTool, ToolName: "python", ToolTitle: "read the quota view's footer", ToolArgs: map[string]any{"code": "# read the quota view's footer\nprint(1)"}, ToolResult: `{"status":"ok","output":"done"}`, Timestamp: 3},
		{Kind: EntryTool, ToolName: "python", ToolTitle: "vet and test the tui package", ToolArgs: map[string]any{"code": "# vet and test the tui package\nprint(1)"}, ToolResult: `{"status":"ok","output":"ok"}`, ToolTrace: &daemon.ToolTrace{Activities: []daemon.ToolActivity{{Kind: "artifact", Target: "quota footer mockup", Artifact: &daemon.ArtifactActivity{ID: "a1", Version: 1}}}}, Timestamp: 4},
		{Kind: EntryAssistant, Speaker: "albedo", Text: shotReply, Timestamp: 5},
		{Kind: EntryTurnEnd, Mood: moodDone, ElapsedMs: 48000, Tools: 2, TokensPerSecond: 61, Timestamp: 6},
	}
}

// shotSkillConversation loads one skill by slash command and another from
// a cell that also read a file.
func shotSkillConversation() []HistoryEntry {
	skill := func(name, scope string) daemon.ToolActivity {
		return daemon.ToolActivity{Kind: "skill", Target: name, Skill: &daemon.SkillActivity{Scope: scope, Source: "/Users/dawn/proj/albedo/.agents/skills/" + name + "/SKILL.md"}}
	}
	return []HistoryEntry{
		{Kind: EntryUser, Speaker: "You", Text: "/research how other daemons stream zstd", Skill: &daemon.SkillLoad{Name: "research", Scope: "built-in", Source: "/nix/store/albedo/priv/skills/research/SKILL.md"}, Timestamp: 1},
		{Kind: EntryTool, ToolName: "python", ToolTitle: "load the gleam design skill and read the encoder", ToolArgs: map[string]any{"code": "# load the gleam design skill and read the encoder\nprint(1)"}, ToolResult: `{"status":"ok","output":"ok"}`, ToolTrace: &daemon.ToolTrace{Activities: []daemon.ToolActivity{
			skill("gleam-design", "workspace"),
			{Kind: "read", Target: "/Users/dawn/proj/albedo/apps/albedo/src/albedo/http/http_api.gleam"},
		}}, Timestamp: 2},
		{Kind: EntryAssistant, Speaker: "albedo", Text: "both stream through `zstd:flush` after each event; the encoder already does.", Timestamp: 3},
		{Kind: EntryTurnEnd, Mood: moodDone, ElapsedMs: 21000, Tools: 1, TokensPerSecond: 58, Timestamp: 4},
	}
}

func shotGlances() []PageGlance {
	return []PageGlance{
		{Title: "active work", Rows: []PageRow{{ID: "91", Text: "blockout review of every tui screen", Tone: ToneActive}}},
		{Title: "open work", Rows: []PageRow{{ID: "89", Text: "license-dead accounts read as no license"}, {ID: "74", Text: "hydrant per-checkout crates"}}},
		{Title: "vents", Rows: []PageRow{{ID: "21", Text: strings.Repeat("ssh master dies with its job ", 2), Tone: ToneMuted}}},
	}
}

func renderTranscriptShot(width, height int, glances []PageGlance, entries ...HistoryEntry) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Glances = glances
	m.Status.Idle = true
	m.SetSize(width, height)
	for _, entry := range entries {
		m.appendSettledEntry(entry)
	}
	m.refreshViewportContent()
	return m.View()
}
