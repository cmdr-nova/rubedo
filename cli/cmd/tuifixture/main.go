// Command tuifixture captures one live session's transcript into the file the
// chat benchmarks replay. It issues only the reads a TUI client makes when it
// opens a session: the snapshot and the history pages. It never writes to the
// daemon and never sends a prompt.
//
//	ALBEDO_HOME=~/.albedo go run ./cmd/tuifixture -session <id> -out /tmp/fx.json
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/platform/config"
)

// capture is one session as the benchmarks replay it. The reset event a real
// stream opens with is rebuilt from Session, because its snapshot carries
// fields (glances, location) the wire type does not marshal.
type capture struct {
	CapturedAt time.Time            `json:"captured_at"`
	Session    capturedSession      `json:"session"`
	Tail       []daemon.StreamEvent `json:"tail"`
	Full       []daemon.StreamEvent `json:"full"`
}

type capturedSession struct {
	ID              string              `json:"id"`
	Title           string              `json:"title"`
	Workspace       string              `json:"workspace"`
	Model           string              `json:"model"`
	Effort          string              `json:"effort"`
	Provider        string              `json:"provider"`
	TranscriptCount int                 `json:"transcript_count"`
	Status          daemon.AgentStatus  `json:"status"`
	Glances         []daemon.PageGlance `json:"glances"`
	// Before is the first row the reset carried, and More whether rows precede it.
	Before int64 `json:"before"`
	More   bool  `json:"more"`
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run() error {
	session := flag.String("session", "", "session id to capture")
	out := flag.String("out", "", "path to write the fixture to")
	pageRows := flag.Int("page", 200, "history rows per page read")
	tail := flag.Int("tail", 120, "history rows the opening stream carries")
	full := flag.Int("full", 4000, "history rows the full transcript keeps, 0 for all")
	flag.Parse()
	if *session == "" || *out == "" {
		flag.Usage()
		return errors.New("-session and -out are required")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	home := config.HomeDir()
	found, err := localdaemon.Discover(ctx, home)
	if err != nil {
		return err
	}
	if found.Kind != localdaemon.Running {
		return fmt.Errorf("no running daemon under %s", home)
	}
	conn, err := daemon.Attach(ctx, found.Snapshot, nil)
	if err != nil {
		return err
	}
	defer conn.HTTPClient().CloseIdleConnections()

	client := daemon.NewChatClient(conn, *session)
	snapshot, err := client.GetSession(ctx)
	if err != nil {
		return fmt.Errorf("read session: %w", err)
	}

	fullEvents, more, err := readHistoryEvents(ctx, client, *pageRows, *full)
	if err != nil {
		return err
	}
	tailEvents := lastRows(fullEvents, *tail)
	carried := capture{
		CapturedAt: time.Now(),
		Session: capturedSession{
			ID: snapshot.ID, Title: snapshot.Title, Workspace: snapshot.Workspace,
			Model: snapshot.Model, Effort: snapshot.Effort, Provider: snapshot.Provider,
			TranscriptCount: snapshot.TranscriptCount, Status: snapshot.Status, Glances: snapshot.Glances,
			Before: firstRowPosition(tailEvents), More: more || len(tailEvents) < len(fullEvents),
		},
		Tail: withoutReset(tailEvents),
		Full: withoutReset(fullEvents),
	}
	writtenBytes, err := writeCapture(*out, carried)
	if err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "%s: %d rows, tail %d rows, %d bytes\n", snapshot.ID, len(carried.Full), len(carried.Tail), writtenBytes)
	return nil
}

func readHistoryEvents(ctx context.Context, client *daemon.ChatClient, pageRows, fullLimit int) ([]daemon.StreamEvent, bool, error) {
	// Newest page first, then backwards, so each page is prepended.
	var pages [][]daemon.StreamEvent
	before := int64(0)
	var more bool
	rows := 0
	for {
		historyPage, histErr := client.History(ctx, before, pageRows)
		if histErr != nil {
			return nil, false, fmt.Errorf("read history: %w", histErr)
		}
		pages = append(pages, historyPage.Events)
		rows += len(historyPage.Events)
		more = historyPage.More
		if !historyPage.More || historyPage.Before == 0 {
			break
		}
		before = historyPage.Before
		if fullLimit > 0 && rows >= fullLimit {
			break
		}
	}

	var fullEvents []daemon.StreamEvent
	for _, page := range slices.Backward(pages) {
		fullEvents = append(fullEvents, page...)
	}
	if fullLimit > 0 && len(fullEvents) > fullLimit {
		fullEvents = fullEvents[len(fullEvents)-fullLimit:]
	}
	return fullEvents, more, nil
}

func firstRowPosition(events []daemon.StreamEvent) int64 {
	for _, event := range events {
		if isRow(event) {
			return event.Position
		}
	}
	return 0
}

func writeCapture(outPath string, carried capture) (int, error) {
	//nolint:musttag // daemon domain structs are serialized directly for local benchmark fixtures
	data, err := json.Marshal(carried)
	if err != nil {
		return 0, err
	}
	if err := os.MkdirAll(filepath.Dir(outPath), 0o750); err != nil {
		return 0, err
	}
	if err := os.WriteFile(outPath, data, 0o600); err != nil {
		return 0, err
	}
	return len(data), nil
}

// lastRows keeps the newest transcript rows and any intervening events.
func lastRows(events []daemon.StreamEvent, rows int) []daemon.StreamEvent {
	if rows <= 0 {
		return events
	}
	for at, event := range slices.Backward(events) {
		if !isRow(event) {
			continue
		}
		rows--
		if rows == 0 {
			return events[at:]
		}
	}
	return events
}

// isRow reports whether an event carries a transcript row.
func isRow(event daemon.StreamEvent) bool {
	switch event.Type {
	case daemon.EventUser, daemon.EventMessage, daemon.EventThinking, daemon.EventTool,
		daemon.EventNote, daemon.EventCompacted, daemon.EventError, daemon.EventTurnCompleted:
		return true
	case daemon.EventReset, daemon.EventRetry, daemon.EventText, daemon.EventInterrupted,
		daemon.EventTurnMembership, daemon.EventToolProgress, daemon.EventUsage, daemon.EventKernel,
		daemon.EventGlances, daemon.EventInvalidate, daemon.EventCommitted, daemon.EventShellCommand,
		daemon.EventSideQuestion:
		return false
	}
	return false
}

// withoutReset drops reset events: the benchmark rebuilds the opening reset
// from the captured session so it carries the glances and status.
func withoutReset(events []daemon.StreamEvent) []daemon.StreamEvent {
	kept := make([]daemon.StreamEvent, 0, len(events))
	for _, evt := range events {
		if evt.Type == daemon.EventReset {
			continue
		}
		kept = append(kept, evt)
	}
	return kept
}
