package tui

import (
	"fmt"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/tuishots"
)

func init() {
	tuishots.Register("chat",
		tuishots.State{Name: "generating-titled", View: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID: "p1",
				Name:   "python",
				Phase:  "generating",
				Title:  "find which go files label python cells",
				Code:   &daemon.ToolCodePreview{Text: "# find which go files label python cells\nprint(1)"},
			}, w, h)
		}},
		tuishots.State{Name: "generating-untitled", View: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID: "p2",
				Name:   "python",
				Phase:  "generating",
				Code:   &daemon.ToolCodePreview{Text: "import os\nprint(os.getcwd())"},
			}, w, h)
		}},
		tuishots.State{Name: "running-titled", View: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID: "p3",
				Name:   "python",
				Phase:  "running",
				Title:  "find which go files label python cells",
				Code:   &daemon.ToolCodePreview{Text: "print(1)"},
			}, w, h)
		}},
		tuishots.State{Name: "running-cjk", View: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID: "p4",
				Name:   "python",
				Phase:  "running",
				Title:  "東京e\u0301界のファイルを検索する",
			}, w, h)
		}},
		tuishots.State{Name: "settled-titled", View: func(w, h int) string {
			return renderSettledChatShot("find which go files label python cells", "# find which go files label python cells\nprint(1)", w, h)
		}},
		tuishots.State{Name: "settled-no-title", View: func(w, h int) string {
			return renderSettledChatShot("", "import os\nprint(os.getcwd())", w, h)
		}},
		tuishots.State{Name: "settled-long-title", View: func(w, h int) string {
			return renderSettledChatShot("examine and categorize all repository files across multiple nested directory structures to compute statistics", "# examine and categorize all repository files across multiple nested directory structures to compute statistics\nx = 1", w, h)
		}},
		tuishots.State{Name: "settled-cjk-title", View: func(w, h int) string {
			return renderSettledChatShot("東京e\u0301界のファイルを検索する", "# 東京e\u0301界のファイルを検索する\nprint('done')", w, h)
		}},
		tuishots.State{Name: "compaction-preparing", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "preparing"}, w, h)
		}},
		tuishots.State{Name: "compaction-pre-hook", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "pre_compact_hook", Hook: new("keep-tasks")}, w, h)
		}},
		tuishots.State{Name: "compaction-pre-hook-asking", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "pre_compact_hook", Hook: new("keep-tasks"), Asking: new(true)}, w, h)
		}},
		tuishots.State{Name: "compaction-post-hook", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "post_compact_hook", Hook: new("hooks.json")}, w, h)
		}},
		tuishots.State{Name: "compaction-summarizing-start", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "summarizing", Total: new(int64(5))}, w, h)
		}},
		tuishots.State{Name: "compaction-summarizing-partial", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "summarizing", Completed: 2, Total: new(int64(5))}, w, h)
		}},
		tuishots.State{Name: "compaction-merging-partial", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "merging", Completed: 1, Total: new(int64(3))}, w, h)
		}},
		tuishots.State{Name: "compaction-notes-partial", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "notes", Completed: 1, Total: new(int64(2))}, w, h)
		}},
		tuishots.State{Name: "compaction-legacy", View: func(w, h int) string { return renderCompactionChatShot(nil, w, h) }},
		tuishots.State{Name: "usage-cost", View: func(w, h int) string {
			return renderUsageChatShot(daemon.Usage{
				Model:              "claude-haiku-5.5",
				PromptTokens:       new(int(396_000)),
				CachedPromptTokens: new(int(392_000)),
				CompletionTokens:   new(int(1_100)),
				Spent:              &daemon.Cost{Usd: 0.4213, Basis: daemon.BasisCounted},
			}, w, h)
		}},
		tuishots.State{Name: "usage-cost-below-a-cent", View: func(w, h int) string {
			return renderUsageChatShot(daemon.Usage{
				Model:              "claude-haiku-5.5",
				PromptTokens:       new(int(1_200)),
				CachedPromptTokens: new(int(0)),
				Spent:              &daemon.Cost{Usd: 0.0018, Basis: daemon.BasisCharged},
			}, w, h)
		}},
		tuishots.State{Name: "usage-no-charge", View: func(w, h int) string {
			return renderUsageChatShot(daemon.Usage{
				Model:              "deepseek-v4.1-flash",
				PromptTokens:       new(int(32_000)),
				CachedPromptTokens: new(int(24_000)),
			}, w, h)
		}},
		tuishots.State{Name: "usage-size-after-compaction", View: func(w, h int) string {
			// A compaction made no call: the footer shows the strategy's size.
			return renderUsageChatShot(daemon.Usage{
				Model:        "claude-haiku-5.5",
				PromptTokens: new(int(12_400)),
				TotalTokens:  new(int(12_400)),
				Size: &daemon.Size{
					Tokens:    12_400,
					Measured:  &daemon.MeasuredSize{Tokens: 9_200, Counted: true},
					Estimated: &daemon.EstimatedSize{Tokens: 3_200, Correction: &daemon.SizeCorrection{PerMille: 1_310, Calibrated: true}},
				},
				Spent: &daemon.Cost{Usd: 0.4213, Basis: daemon.BasisCounted},
			}, w, h)
		}},
		tuishots.State{Name: "usage-size-counted", View: func(w, h int) string {
			return renderUsageChatShot(daemon.Usage{
				Model:        "claude-haiku-5.5",
				PromptTokens: new(int(12_400)),
				TotalTokens:  new(int(12_400)),
				Size:         &daemon.Size{Tokens: 12_400, Measured: &daemon.MeasuredSize{Tokens: 12_400}},
			}, w, h)
		}},
		tuishots.State{Name: "usage-cost-after-model-switch", View: func(w, h int) string {
			// The last call used the old model. The spend belongs to the session,
			// so it still shows.
			return renderUsageChatShotForModel(daemon.Usage{
				Model:              "claude-haiku-5.5",
				PromptTokens:       new(int(396_000)),
				CachedPromptTokens: new(int(392_000)),
				Spent:              &daemon.Cost{Usd: 0.4213, Basis: daemon.BasisCounted},
			}, "deepseek-v4.1-flash", w, h)
		}},
		tuishots.State{Name: "fast-off", View: func(w, h int) string { return renderFastChatShot(false, w, h) }},
		tuishots.State{Name: "fast-on", View: func(w, h int) string { return renderFastChatShot(true, w, h) }},
		tuishots.State{Name: "direnv-blocked", View: renderDirenvChatShot},
		tuishots.State{Name: "background-jobs-nested", View: renderBackgroundJobsChatShot},
		tuishots.State{Name: "cell-running-jobs", View: renderCellRunningJobsChatShot},
		tuishots.State{Name: "inline-skill", View: func(w, h int) string {
			return renderCommandMenuChatShot("Review this patch with $baby", w, h)
		}},
		tuishots.State{Name: "command-argument-choices", View: func(w, h int) string {
			return renderCommandMenuChatShot("/reload ", w, h)
		}},
		tuishots.State{Name: "command-argument-filtered", View: func(w, h int) string {
			return renderCommandMenuChatShot("/reload m", w, h)
		}},
		tuishots.State{Name: "shell-running", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-1", Command: "printf output", Status: "running", Output: "first\nsecond\nthird\nfourth\nfifth\nsixth\n", OutputBytes: 38}, false, w, h)
		}},
		tuishots.State{Name: "shell-collapsed", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-2", Command: "echo foobar", Status: "completed", ExitCode: new(int64(0)), Output: "foobar\nsecond\nthird\nfourth\nfifth\nsixth\n", OutputBytes: 39}, false, w, h)
		}},
		tuishots.State{Name: "shell-queued-for-agent", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-queued", Command: "echo foobar", Status: "completed", Delivery: "pending", Output: "foobar\n"}, false, w, h)
		}},
		tuishots.State{Name: "shell-sent-to-agent", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-sent", Command: "echo foobar", Status: "completed", Delivery: "delivered", Output: "foobar\n"}, false, w, h)
		}},
		tuishots.State{Name: "shell-legacy-unknown", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-legacy", Command: "echo foobar", Status: "completed", Delivery: "unknown", Output: "foobar\n"}, false, w, h)
		}},
		tuishots.State{Name: "shell-running-pending", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-running-pending", Command: "echo foobar", Status: "running", Delivery: "pending", Output: ""}, false, w, h)
		}},
		tuishots.State{Name: "shell-expanded", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-3", Command: "cat report.txt", Status: "completed", ExitCode: new(int64(0)), Output: "row 1\nrow 2\nrow 3\nrow 4\nrow 5\nrow 6\nrow 7\nrow 8\n", OutputBytes: 48}, true, w, h)
		}},
		tuishots.State{Name: "shell-empty", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-4", Command: "true", Status: "completed", ExitCode: new(int64(0))}, false, w, h)
		}},
		tuishots.State{Name: "shell-error", View: func(w, h int) string {
			msg := "permission denied"
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-5", Command: "./deploy.sh", Status: "failed", Error: &msg, Output: "could not execute command\n", OutputBytes: 23}, false, w, h)
		}},
		tuishots.State{Name: "shell-cancelled", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-6", Command: "sleep 60", Status: "cancelled", Output: "stopped after 3 seconds\n", OutputBytes: 24}, false, w, h)
		}},
	)
	for index, animation := range fastAnimations {
		for tick := range animation {
			tuishots.Register("chat", tuishots.State{
				Name: fmt.Sprintf("fast-faces-%d-frame-%d", index, tick),
				View: func(w, h int) string { return renderFastFaceShot(index, tick, w, h) },
			})
		}
	}
}

func renderLiveChatShot(progress *daemon.ToolProgress, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	client := daemon.NewChatClient(conn, session.ID)
	m := NewChatModel(session, client)
	m.handleStreamEvent(daemon.StreamEvent{
		Type:     daemon.EventToolProgress,
		Progress: progress,
	})
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

func renderSettledChatShot(title, code string, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	client := daemon.NewChatClient(conn, session.ID)
	m := NewChatModel(session, client)
	m.handleStreamEvent(daemon.StreamEvent{
		Type:       daemon.EventTool,
		ToolName:   "python",
		ToolTitle:  title,
		ToolArgs:   map[string]any{"code": code},
		ToolResult: `{"status":"ok","output":"done"}`,
	})
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

func renderCompactionChatShot(progress *protocol.CompactionProgress, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	phase := daemon.PhaseCompacting
	m.Status.Running, m.Status.Phase = true, &phase
	if progress != nil {
		progress.StartedAt = time.Now().Add(-67 * time.Second).Format(time.RFC3339)
	}
	m.Status.Compaction = progress
	m.SetSize(width, height)
	return m.View()
}

func renderFastFaceShot(index, tick, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5", Fast: true}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Status.Running = true
	phase := daemon.PhasePreparing
	m.Status.Phase = &phase
	m.SetSize(width, height)
	m.ProgressFrame = tick
	for m.moodSeed = 0; m.phaseMood().pick(m.moodSeed, len(fastAnimations)) != index; {
		m.moodSeed++
	}
	return m.View()
}

// renderUsageChatShot renders a settled chat. Its footer shows the cache share
// of the last call and the total spend of the session.
func renderUsageChatShot(usage daemon.Usage, width, height int) string {
	return renderUsageChatShotForModel(usage, usage.Model, width, height)
}

// renderUsageChatShotForModel renders the same footer as renderUsageChatShot,
// for a session whose current model is not the model of the usage.
func renderUsageChatShotForModel(usage daemon.Usage, model string, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: model, Provider: "github-copilot"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Usage = &usage
	window, windowModel := 400_000, usage.Model
	m.window, m.windowModel = &window, &windowModel
	m.SetSize(width, height)
	return m.View()
}

func renderBackgroundJobsChatShot(width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	started := time.Now().Add(-2 * time.Minute).UnixMilli()
	cellID := "s/call-1"
	count := int64(2)
	m.Status.Idle = true
	m.Status.KernelJobs = &count
	m.Status.RunningJobs = []protocol.KernelJob{
		{ID: cellID, Command: "watch CI pipelines for 22b97eb1 and 03d1d869", Kind: "cell", StartedAt: started},
		{ID: "job-2", Command: "cargo test --release --locked", Kind: "command", ParentID: &cellID, StartedAt: started + 10_000},
		{ID: "job-3", Command: "nix develop -c npm --prefix web run check", Kind: "command", StartedAt: started - 30_000},
	}
	m.SetSize(width, height)
	return m.View()
}

func renderCellRunningJobsChatShot(width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	started := time.Now().Add(-time.Minute).UnixMilli()
	m.Status.Running = true
	m.rememberProgress(&daemon.ToolProgress{CallID: "call-1", Name: "python", Phase: "running"})
	m.Status.RunningJobs = []protocol.KernelJob{
		{ID: "f3a9", Command: "go -C cli test ./...", Kind: "command", StartedAt: started + 2000},
		{ID: "0b17", Command: "cargo test --release --locked", Kind: "command", StartedAt: started},
		{ID: "7c42", Command: "npm --prefix web run check", Kind: "command", StartedAt: started + 1000},
	}
	m.SetSize(width, height)
	return m.View()
}

func renderFastChatShot(fast bool, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5", Effort: "high", Fast: fast}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.SetSize(width, height)
	return m.View()
}

func renderShellChatShot(command daemon.ShellCommand, expanded bool, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	entry := shellEntry(command)
	entry.ShellOutputLoaded = expanded
	if expanded {
		entry.ShellExpandedOutput = command.Output
	}
	m.History.Append(entry)
	if expanded {
		m.Renderer.Open = map[string]bool{entryKey(entry): true}
	}
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

func renderCommandMenuChatShot(input string, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.CommandMenu.Catalog = []daemon.SessionCommand{{
		Name:      "/reload",
		Arguments: []daemon.CommandArgument{{Name: "target", Description: "reload target", Choices: []string{"session", "models", "both"}}},
	}}
	m.CommandMenu.Catalog = append(m.CommandMenu.Catalog, daemon.SessionCommand{Name: "/babysit-pr", SkillName: "babysit-pr", Description: "Monitor a pull request through review and CI until the outstanding checks and comments are resolved."})
	m.TextArea.SetValue(input)
	m.SetSize(width, height)
	return m.View()
}

// renderDirenvChatShot is a fresh chat whose folder's .envrc direnv blocks.
func renderDirenvChatShot(width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.SetSize(width, height)
	m.syncLocalPrompt(func(name string) bool { return name == "direnv" })
	blocked := m.localPrompt.Request()
	blocked.Envrc = session.Workspace + "/.envrc"
	m, _ = m.Update(blocked)
	m.refreshViewportContent()
	return m.View()
}
