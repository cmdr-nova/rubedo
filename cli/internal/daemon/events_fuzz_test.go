package daemon

import (
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"
)

// FuzzDecodeChatEvent fuzzes decodeChatEvent across all known event types,
// unknown future types, malformed JSON, invalid UTF-8, duplicate/missing keys,
// and boundary conditions.
func FuzzDecodeChatEvent(f *testing.F) {
	seeds := []string{
		``,
		`null`,
		`[]`,
		`{}`,
		`{"type":"","data":{}}`,
		`{"type":"text","data":null}`,
		`{"type":"text","sequence":0,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}`,
		`{"type":"text","sequence":1,"data":{"run_id":"r1","message_id":"m1","text":"hi","elapsed_ms":12}}`,
		`{"type":"thinking","sequence":2,"data":{"run_id":"r1","message_id":"m2","text":"hmm"}}`,
		`{"type":"reset","data":{"reason":"initial"}}`,
		`{"type":"reset","data":{"reason":"generation_changed"}}`,
		`{"type":"reset","data":{"reason":"replay_unavailable"}}`,
		`{"type":"reset","data":{"reason":"recovery"}}`,
		`{"type":"reset","data":{"reason":"bogus"}}`,
		`{"type":"status","sequence":1,"data":{"phase":"idle","run_id":null,"interrupt_requested":false,"blocking_reason":null}}`,
		`{"type":"status","sequence":1,"data":{"phase":"generating","run_id":"r1","interrupt_requested":true,"blocking_reason":{"code":"x","detail":"d"}}}`,
		`{"type":"input","sequence":1,"data":{"input":{"id":"in1","kind":"chat","state":"queued","order":1,"created_at":"2026-01-01T00:00:00Z","turn":{"id":"t1"}}}}`,
		`{"type":"message","sequence":1,"data":{"entry":{"id":"e1","position":1,"kind":"assistant","content":[{"kind":"text","text":"hello"}]},"replaces_live_ids":["m1"]}}`,
		`{"type":"message","sequence":1,"data":{"entry":{"id":"e2","position":2,"kind":"user","turn_type":"chat","content":[{"kind":"text","text":"hi"},{"kind":"json","field":"skill","value":{"name":"s","scope":"user","source":"src"}}]},"replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry":{"id":"e3","position":3,"kind":"thinking","thinking_duration_ms":42,"content":[{"kind":"text","text":"hmm"}]},"replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry":{"id":"e4","position":4,"kind":"tool_result","tool":{"tool_call_id":"tc1","progress_call_id":"pc1","name":"bash","status":"ok"},"content":[{"kind":"json","field":"arguments","value":{"cmd":"ls"}},{"kind":"json","field":"result","value":"ok"},{"kind":"trace","trace":{"activities":[{"kind":"run","target":"ls"}],"changes":[]}}]},"replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry":{"id":"e5","position":5,"kind":"shell_command","content":[{"kind":"json","field":"shell_command","value":{"id":"sh1","command":"ls","status":"completed","output":"ok","output_bytes":2,"history_seq":5,"started_at":1}}]},"replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry":{"id":"e6","position":6,"kind":"compaction","content":[{"kind":"text","text":"summary"},{"kind":"json","field":"strategy","value":"auto"},{"kind":"json","field":"evicted_entries","value":3}]},"replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry":{"id":"e7","position":7,"kind":"continuation","content":[]},"replaces_live_ids":[]}}`,
		`{"type":"note","sequence":1,"data":{"entry_id":"e1","origin":"system","text":"hi","mail":null}}`,
		`{"type":"shell_command","sequence":1,"data":{"shell_command":{"id":"sh1","command":"ls","status":"running","output":"","output_bytes":0,"started_at":1}}}`,
		`{"type":"shell_command","sequence":1,"data":{"shell_command":{"id":"sh1","command":"ls","status":"completed","output":"ok","output_bytes":2,"exit_code":0,"history_seq":1,"started_at":1}}}`,
		`{"type":"side_question","sequence":1,"data":{"side_question":{"id":"sq1","question":"why?","status":"running","asked_at":1}}}`,
		`{"type":"side_question","sequence":1,"data":{"side_question":{"id":"sq1","question":"why?","status":"answered","answer":"because","asked_at":1}}}`,
		`{"type":"side_question","sequence":1,"data":{"side_question":{"id":"sq1","question":"why?","status":"failed","error":"boom","asked_at":1}}}`,
		`{"type":"tool_progress","sequence":1,"data":{"progress":null}}`,
		`{"type":"tool_progress","sequence":1,"data":{"progress":{"call_id":"c1","name":"bash","phase":"running","title":"running","preview":{"text":"echo 1","offset_scalars":0}}}}`,
		`{"type":"tool","sequence":1,"data":{"tool_call_id":"tc1","progress_call_id":"pc1","name":"bash","status":"ok","arguments":{"cmd":"ls"},"result":"done","trace":{"activities":[{"kind":"run","target":"ls"}],"changes":[]},"content_complete":true,"reference":null}}`,
		`{"type":"usage","sequence":1,"data":{"model":"m","prompt_tokens":10,"completion_tokens":5,"total_tokens":15,"observed_at":"2026-01-01T00:00:00Z","cache_fade":[{"at":"2026-01-01T00:05:00Z","cached_tokens":4}]}}`,
		`{"type":"kernel","sequence":1,"data":{"kernel":{"state":"connected","stale":false}}}`,
		`{"type":"glances","sequence":1,"data":{"glances":[{"id":"g1","label":"L","text":"T"}]}}`,
		`{"type":"committed","sequence":1,"data":{"high_water":5,"replaces_live_ids":["m1"],"replaces_all_live":false}}`,
		`{"type":"committed","sequence":1,"data":{"high_water":5,"replaces_live_ids":[""],"replaces_all_live":false}}`,
		`{"type":"turn_completed","sequence":1,"data":{"run_id":"r1","state":"completed","input_ids":["i1"],"input_count":1,"truncated":false}}`,
		`{"type":"turn_completed","sequence":1,"data":{"run_id":"r1","state":"abandoned","input_ids":[],"input_count":0,"truncated":true}}`,
		`{"type":"retry","sequence":1,"data":{"run_id":"r1","attempt":1,"reason":{"code":"rate_limit","detail":"slow"},"delay_ms":500}}`,
		`{"type":"compacted","sequence":1,"data":{"evicted_entries":4,"summary":"short","strategy":"default"}}`,
		`{"type":"error","sequence":1,"data":{"run_id":null,"code":"internal","message":"oops"}}`,
		`{"type":"error","sequence":1,"data":{"run_id":"r1","code":"history_publication_failed","message":"retry"}}`,
		`{"type":"invalidate","sequence":1,"data":{"kind":"session","url":"/sessions/s1"}}`,
		`{"type":"invalidate","sequence":1,"data":{"kind":"extension","url":"//evil.example/x"}}`,
		`{"type":"failure","data":{"code":"boom","detail":"dead"}}`,
		`{"type":"future.event","sequence":1,"data":{"nested":[1,2,3]}}`,
		"{\"type\":\"text\",\"sequence\":1,\"data\":{\"run_id\":\"r\",\"message_id\":\"m\",\"text\":\"\xff\xfe\"}}",
		`{"type":"text","type":"reset","sequence":1,"data":{"reason":"initial"}}`,
	}
	for _, s := range seeds {
		f.Add([]byte(s))
	}

	f.Fuzz(func(t *testing.T, raw []byte) {
		if len(raw) > 64*1024 {
			return
		}
		checkChatEventInvariants(t, raw)
		_ = decodeAPIError(500, raw)
	})
}

func checkChatEventInvariants(t *testing.T, raw []byte) {
	t.Helper()
	ev, ok, err := decodeChatEvent(raw)
	if err != nil {
		if ok || ev != nil {
			t.Fatalf("decodeChatEvent returned non-nil event alongside error %v: %+v", err, ev)
		}
		return
	}
	if !ok {
		return
	}
	if ev.Type == "" {
		t.Fatalf("decodeChatEvent returned empty Type without error: %+v", ev)
	}
	if ev.Type != EventReset && ev.Sequence < 1 {
		t.Fatalf("non-reset event %q accepted with sequence %d", ev.Type, ev.Sequence)
	}

	switch ev.Type {
	case EventReset:
		switch ev.Reset {
		case ResetInitial, ResetGenerationChanged, ResetReplayUnavailable, ResetRecovery:
		default:
			t.Fatalf("invalid reset reason accepted: %q", ev.Reset)
		}
	case EventText:
		if ev.TurnID == "" || ev.MessageID == "" {
			t.Fatalf("live text event missing identity: %+v", ev)
		}
	case EventThinking:
		if ev.EntryID == "" && (ev.TurnID == "" || ev.MessageID == "") {
			t.Fatalf("live thinking event missing identity: %+v", ev)
		}
		if ev.EntryID != "" && ev.Position < 1 {
			t.Fatalf("history thinking event missing position: %+v", ev)
		}
	case EventShellCommand:
		if ev.ShellCommand == nil || ev.ShellCommand.ID == "" || ev.ShellCommand.Command == "" ||
			!utf8.ValidString(ev.ShellCommand.Output) || ev.ShellCommand.OutputBytes < int64(len(ev.ShellCommand.Output)) ||
			ev.ShellCommand.OutputBytes > maxShellOutputBytes {
			t.Fatalf("invalid shell_command accepted: %+v", ev.ShellCommand)
		}
	case EventSideQuestion:
		if ev.SideQuestion == nil || ev.SideQuestion.ID == "" || ev.SideQuestion.Question == "" ||
			len(ev.SideQuestion.Question) > maxSideQuestionBytes || !utf8.ValidString(ev.SideQuestion.Question) ||
			strings.ContainsRune(ev.SideQuestion.Question, 0) || ev.SideQuestion.AskedAt < 0 {
			t.Fatalf("invalid side_question accepted: %+v", ev.SideQuestion)
		}
	case EventToolProgress:
		if len(raw) > 8192 {
			t.Fatalf("oversized tool_progress accepted: %d bytes", len(raw))
		}
		if ev.Progress != nil {
			checkToolProgressInvariants(t, ev.Progress)
		}
	case EventTool:
		if ev.EntryID == "" && (ev.CallID == "" || ev.ProgressCallID == "" || ev.ToolName == "") {
			t.Fatalf("live tool event missing identity: %+v", ev)
		}
		if ev.EntryID != "" && ev.Position < 1 {
			t.Fatalf("history tool event missing position: %+v", ev)
		}
		if ev.ToolTrace != nil {
			checkToolTraceInvariants(t, ev.ToolTrace)
		}
	case EventUsage:
		if ev.Usage == nil {
			t.Fatalf("usage event has nil Usage")
		}
	case EventKernel:
		if ev.Kernel == nil {
			t.Fatalf("kernel event has nil Kernel")
		}
	case EventGlances:
		if len(ev.Glances) > 16 {
			t.Fatalf("glances event exceeded cap: %d", len(ev.Glances))
		}
	case EventCommitted:
		if ev.Seq < 0 || ev.ReplacesLiveIDs == nil || len(ev.ReplacesLiveIDs) > 256 || slices.Contains(ev.ReplacesLiveIDs, "") {
			t.Fatalf("invalid committed event accepted: %+v", ev)
		}
	case EventTurnCompleted:
		if ev.TurnID == "" || ev.SubmissionIDs == nil {
			t.Fatalf("invalid turn_completed accepted: %+v", ev)
		}
		switch ev.Outcome {
		case OutcomeCompleted, OutcomeInterrupted, OutcomeFailed:
		default:
			t.Fatalf("invalid turn outcome accepted: %q", ev.Outcome)
		}
	case EventError:
		if ev.Code == "history_publication_failed" {
			t.Fatalf("history_publication_failed must return an APIError, not a normal event")
		}
	case EventInvalidate:
		if ev.Invalidation == nil || !strings.HasPrefix(ev.Invalidation.URL, "/") || strings.HasPrefix(ev.Invalidation.URL, "//") {
			t.Fatalf("invalid invalidate event accepted: %+v", ev.Invalidation)
		}
		flags := 0
		for _, flag := range []bool{ev.Invalidation.Session, ev.Invalidation.Settings, ev.Invalidation.Catalog, ev.Invalidation.Context, ev.Invalidation.Extension} {
			if flag {
				flags++
			}
		}
		if flags != 1 {
			t.Fatalf("invalidate event must set exactly 1 resource flag, got %d: %+v", flags, ev.Invalidation)
		}
	case EventTurnMembership:
		if ev.Receipt == nil || ev.OperationID == "" || ev.TurnID == "" || len(ev.SubmissionIDs) != 1 {
			t.Fatalf("invalid turn_membership event accepted: %+v", ev)
		}
	case EventRetry, EventInterrupted, EventMessage, EventUser, EventNote, EventCompacted:
	default:
		if ev.Type == "status" && (ev.Status == nil || ev.Status.Phase == nil) {
			t.Fatalf("invalid status event accepted: %+v", ev)
		}
		if ev.Type == "input" && (ev.Receipt == nil || ev.OperationID == "") {
			t.Fatalf("invalid input event accepted: %+v", ev)
		}
	}
}

func checkToolProgressInvariants(t *testing.T, p *ToolProgress) {
	t.Helper()
	if p.CallID == "" || p.Name == "" || len(p.Name) > 100 {
		t.Fatalf("invalid ToolProgress identity: %+v", p)
	}
	if p.Phase != "generating" && p.Phase != "running" {
		t.Fatalf("invalid ToolProgress phase: %q", p.Phase)
	}
	if utf8.RuneCountInString(p.Title) > 160 || len(p.Title) > 400 {
		t.Fatalf("ToolProgress title exceeds bounds: runes=%d bytes=%d", utf8.RuneCountInString(p.Title), len(p.Title))
	}
	if p.Code != nil {
		if p.Code.Offset < 0 || utf8.RuneCountInString(p.Code.Text) > 512 || len(p.Code.Text) > 2048 {
			t.Fatalf("ToolProgress code preview exceeds bounds: %+v", p.Code)
		}
	}
}

func checkToolTraceInvariants(t *testing.T, trace *ToolTrace) {
	t.Helper()
	if len(trace.Activities) > 64 || len(trace.Changes) > 16 {
		t.Fatalf("ToolTrace exceeds caps: activities=%d changes=%d", len(trace.Activities), len(trace.Changes))
	}
	for i, act := range trace.Activities {
		switch act.Kind {
		case "read", "search", "list", "run", "web", "display", "mcp", "cua":
		case "artifact":
			if act.Artifact == nil || act.Artifact.ID == "" || act.Artifact.Version < 1 {
				t.Fatalf("activity %d has invalid artifact: %+v", i, act)
			}
		case "skill":
			if act.Skill == nil || act.Target == "" {
				t.Fatalf("activity %d has invalid skill: %+v", i, act)
			}
		default:
			t.Fatalf("activity %d has invalid kind %q", i, act.Kind)
		}
		if utf8.RuneCountInString(act.Target) > 1000 || utf8.RuneCountInString(act.Detail) > 16000 {
			t.Fatalf("activity %d exceeds rune bounds", i)
		}
		if act.MS != nil && *act.MS < 0 {
			t.Fatalf("activity %d has negative MS %d", i, *act.MS)
		}
	}
	snapshotBytes := 0
	for i, ch := range trace.Changes {
		if ch.OldText != nil {
			if len(*ch.OldText) > 128*1024 {
				t.Fatalf("change %d OldText exceeds 128 KiB", i)
			}
			snapshotBytes += len(*ch.OldText)
		}
		if ch.NewText != nil {
			if len(*ch.NewText) > 128*1024 {
				t.Fatalf("change %d NewText exceeds 128 KiB", i)
			}
			snapshotBytes += len(*ch.NewText)
		}
		if snapshotBytes > 256*1024 || utf8.RuneCountInString(ch.Path) > 1000 {
			t.Fatalf("change %d exceeds snapshot or path bounds", i)
		}
		switch ch.Kind {
		case "unavailable":
			if utf8.RuneCountInString(ch.Reason) > 1000 {
				t.Fatalf("change %d Reason exceeds 1000 runes", i)
			}
		case "diff":
			if utf8.RuneCountInString(ch.Diff) > 16000 || ch.Added < 0 || ch.Removed < 0 {
				t.Fatalf("change %d invalid diff: added=%d removed=%d", i, ch.Added, ch.Removed)
			}
		default:
			t.Fatalf("change %d has invalid kind %q", i, ch.Kind)
		}
	}
}

func checkAgentEventInvariants(t *testing.T, raw []byte) {
	t.Helper()
	ev, ok, err := decodeAgentEvent(raw)
	if err != nil {
		if ok || ev != nil {
			t.Fatalf("decodeAgentEvent returned non-nil event alongside error %v: %+v", err, ev)
		}
		return
	}
	if !ok {
		return
	}
	switch ev.Type {
	case AgentReady, AgentOverflow, AgentReset, AgentMail, AgentInvalidate:
	case AgentActivity:
		if ev.Session == "" || ev.Cursor == nil || !validGeneration(ev.Cursor.Generation) || ev.Cursor.Sequence < 0 {
			t.Fatalf("invalid AgentActivity identity/cursor: %+v", ev)
		}
		if ev.Status == nil || ev.Activity == nil || len(ev.CurrentProgress) > maxActiveToolProgress {
			t.Fatalf("invalid AgentActivity payload: %+v", ev)
		}
		if len(ev.Activity.Lines) > 12 || ev.Activity.OutputScalars < 0 || ev.Activity.OutputUTF8Bytes < 0 {
			t.Fatalf("invalid AgentActivity lines/counters: %+v", ev.Activity)
		}
		seen := make(map[string]bool, len(ev.CurrentProgress))
		for i := range ev.CurrentProgress {
			p := &ev.CurrentProgress[i]
			if seen[p.CallID] {
				t.Fatalf("duplicate progress CallID %q in AgentActivity", p.CallID)
			}
			seen[p.CallID] = true
			checkToolProgressInvariants(t, p)
		}
	default:
		t.Fatalf("unexpected AgentEventType %q returned non-nil", ev.Type)
	}
}

// FuzzDecodeParsers fuzzes ParseToolTrace, decodeToolProgress,
// decodeAgentEvent, object, and decodeRequired on arbitrary JSON/byte inputs.
func FuzzDecodeParsers(f *testing.F) {
	seeds := []string{
		``,
		`null`,
		`{}`,
		`[]`,
		`{"activities":[{"kind":"read","target":"a.go","ms":5,"ok":true}],"changes":[{"kind":"diff","path":"a.go","diff":"+x","added":1,"removed":0}]}`,
		`{"activities":[{"kind":"artifact","target":"t","artifact":{"id":"art1","version":1}},{"kind":"skill","target":"s","skill":{"scope":"user","source":"local"}}],"changes":[{"kind":"unavailable","path":"b.go","reason":"binary"}]}`,
		`{"activities":[{"kind":"artifact","target":"t","artifact":{"id":"art1","version":0}}],"changes":[]}`,
		`{"activities":[{"kind":"read","target":"a","ms":-1}],"changes":[]}`,
		`{"call_id":"c1","name":"bash","phase":"generating","title":"t","preview":{"text":"echo","offset_scalars":2}}`,
		`{"call_id":"c1","name":"bash","phase":"invalid"}`,
		`{"type":"ready","data":{}}`,
		`{"type":"reset","data":{"reason":"initial"}}`,
		`{"type":"overflow","data":{}}`,
		`{"type":"failure","data":{"code":"x","detail":"y"}}`,
		`{"type":"invalidate","data":{"urls":["/sessions"],"session_ids":["s1"],"scope_dirty":true}}`,
		`{"type":"activity","data":{"session_id":"s1","cursor":{"generation":"` + generationA + `","sequence":1},"status":{"phase":"idle","run_id":null,"interrupt_requested":false,"blocking_reason":null},"current_progress":[],"activity":{"observed_at":"2026-01-01T00:00:00Z","lines":[{"kind":"assistant","text":"hi"}],"output_scalars":2,"output_utf8_bytes":2}}}`,
		`{"type":"mail","data":{"mail_id":"m1","receiver_session_id":"s2","kind":"note","bytes":10}}`,
		`{"type":"unknown.collection","data":{"k":"v"}}`,
		"{\x00\"bad\":\xff}",
	}
	for _, s := range seeds {
		f.Add([]byte(s))
	}

	f.Fuzz(func(t *testing.T, raw []byte) {
		if len(raw) > 64*1024 {
			return
		}

		if trace := ParseToolTrace(raw); trace != nil {
			checkToolTraceInvariants(t, trace)
		}

		if progress, present, err := decodeToolProgress(raw); err == nil {
			if !present {
				if progress != nil || string(raw) != "null" {
					t.Fatalf("decodeToolProgress returned present=false without error for %q", raw)
				}
			} else {
				if progress == nil {
					t.Fatalf("decodeToolProgress returned present=true with nil progress for %q", raw)
				}
				if len(raw) > 8192 {
					t.Fatalf("decodeToolProgress accepted %d-byte payload", len(raw))
				}
				checkToolProgressInvariants(t, progress)
			}
		} else if present || progress != nil {
			t.Fatalf("decodeToolProgress returned non-nil progress alongside error %v", err)
		}

		checkAgentEventInvariants(t, raw)

		fields, objErr := object(raw)
		if objErr == nil {
			if fields == nil {
				t.Fatalf("object() returned nil map without error for %q", raw)
			}
			if !json.Valid(raw) {
				t.Fatalf("object() accepted invalid JSON %q", raw)
			}
		}

		var target map[string]any
		reqErr := decodeRequired(raw, &target, "type")
		if reqErr == nil {
			if _, hasType := target["type"]; !hasType {
				t.Fatalf("decodeRequired accepted object missing required key 'type': %q", raw)
			}
		} else {
			var fieldErr *responseFieldError
			_ = errors.As(reqErr, &fieldErr)
		}
	})
}
