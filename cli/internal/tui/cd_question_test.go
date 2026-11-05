// The /cd question's keys and the move it drives against a fake daemon. The
// e2e suite has no second host to move to; these pin what the box does with
// each key, that the highlight follows the preflight only until a key moves
// it, and that a target that never answers ends in the banner, not a hang.
package tui

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"albedo/cli/internal/attach"
	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

var (
	keyEnter = tea.KeyPressMsg{Code: tea.KeyEnter}
	keyEsc   = tea.KeyPressMsg{Code: tea.KeyEscape}
	keyDown  = tea.KeyPressMsg{Code: tea.KeyDown}
	keyUp    = tea.KeyPressMsg{Code: tea.KeyUp}
)

func TestCDQuestionHighlightsYesOnlyWhenTheTargetCanTakeIt(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	if q.yes || q.key(keyEnter) != cdChooseNo {
		t.Fatal("while checking, enter must do no")
	}
	q.checked(daemon.TransferPreflight{Available: true}, nil)
	if !q.yes || q.key(keyEnter) != cdChooseYes {
		t.Fatal("an available target highlights yes")
	}
	if q.key(keyDown); q.yes || q.key(keyEnter) != cdChooseNo {
		t.Fatal("↓ moves to no")
	}

	refused := newCDQuestion("a", cdShotTarget, nil)
	refused.checked(daemon.TransferPreflight{Reason: "protocol mismatch"}, nil)
	for _, key := range []tea.KeyPressMsg{keyUp, keyDown} {
		if refused.key(key); refused.yes {
			t.Fatal("↑↓ must skip an unavailable yes")
		}
	}
	if refused.key(keyEnter) != cdChooseNo {
		t.Fatal("no still works when yes is unavailable")
	}
}

func TestCDQuestionKeepsAHighlightMovedBeforeThePreflightAnswered(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	q.key(keyDown)
	q.checked(daemon.TransferPreflight{Available: true}, nil)
	if q.yes {
		t.Fatal("the answer moved the highlight from under a key already pressed")
	}
}

func TestCDQuestionIgnoresStrayKeysAndEscChangesNothing(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	q.checked(daemon.TransferPreflight{Available: true}, nil)
	for _, key := range []tea.KeyPressMsg{typed("y"), typed("n"), {Code: tea.KeySpace}} {
		if q.key(key) != cdNothing || !q.yes {
			t.Fatalf("%q answered the question", key.String())
		}
	}
	if q.key(keyEsc) != cdClose {
		t.Fatal("esc must close")
	}
	q.phase = cdMoving
	if q.key(keyEnter) != cdNothing || q.key(keyEsc) != cdHide {
		t.Fatal("while moving only esc acts, and it hides")
	}
	q.phase = cdFailed
	if q.key(keyEnter) != cdChooseYes || q.key(keyEsc) != cdClose {
		t.Fatal("a failure retries on enter and closes on esc")
	}
}

func TestCDTypedLocalFolderAsksNothing(t *testing.T) {
	if _, remote := cdTarget(shotHere, "../other"); remote {
		t.Fatal("a local folder asked the question")
	}
	if target, remote := cdTarget(shotHere, "vassago:fleet"); !remote || target != "vassago:~/fleet" {
		t.Fatalf("target = %q, %v", target, remote)
	}
}

// moveDaemon is a fake source daemon that can move a session.
type moveDaemon struct {
	moves []map[string]string
	mu    sync.Mutex
	polls int
}

func (d *moveDaemon) serve(t *testing.T) *daemon.Connection {
	return commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		d.mu.Lock()
		defer d.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.URL.Path == "/transfers/preflight":
			if r.URL.Query().Get("target") != cdShotTarget || r.URL.Query().Get("session_id") != "a" {
				t.Errorf("preflight asked %s", r.URL.RawQuery)
			}
			_, _ = io.WriteString(w, `{"available":true,"reason":null,"target_daemon":{"host":"vassago","protocol":1,"home":"/home/ana/.albedo"},"bytes":1024,"sessions":["a"]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/sessions/a/move":
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			d.moves = append(d.moves, body)
			w.WriteHeader(http.StatusAccepted)
			_, _ = io.WriteString(w, `{"id":"`+body["transfer_id"]+`","session_id":"a","target":"`+cdShotTarget+`","state":"copying","progress":{"bytes_done":10,"bytes_total":1024},"error":null,"reason":null,"target_session_id":null,"target_home":null,"lost":[],"bindings":[]}`)
		case strings.HasPrefix(r.URL.Path, "/transfers/"):
			d.polls++
			_, _ = io.WriteString(w, `{"id":"x","session_id":"a","target":"`+cdShotTarget+`","state":"active","progress":{"bytes_done":1024,"bytes_total":1024},"error":null,"reason":null,"target_session_id":"a","target_home":"/home/ana/.albedo","lost":["python namespace"],"bindings":[]}`)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})
}

// settleCD runs cmd and feeds what it returns back into app until nothing is
// left but ticks, which it drops.
func settleCD(t *testing.T, app *AppModel, cmd tea.Cmd) {
	t.Helper()
	queue := []tea.Cmd{cmd}
	for len(queue) > 0 {
		next := queue[0]
		queue = queue[1:]
		if next == nil {
			continue
		}
		done := make(chan tea.Msg, 1)
		go func() { done <- next() }()
		var msg tea.Msg
		select {
		case msg = <-done:
		case <-time.After(5 * time.Second):
			t.Fatal("a command did not return")
		}
		switch msg := msg.(type) {
		case tea.BatchMsg:
			queue = append(queue, msg...)
			continue
		case cdTickMsg, nil:
			continue
		}
		_, more := app.Update(msg)
		queue = append(queue, more)
	}
}

func TestCDYesMovesThenShowsAnUnreachableTargetInTheBanner(t *testing.T) {
	fake := &moveDaemon{}
	session := cdShotSession()
	app := NewAppModel(fake.serve(t), Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	defer app.Chat.Close()
	var opened []string
	app.openAttachment = func(_ context.Context, host, home string) (*attach.Attachment, error) {
		opened = append(opened, host+" "+home)
		return nil, errors.New("connection refused")
	}
	app.Update(tea.WindowSizeMsg{Width: 120, Height: 30})
	_, cmd := app.Update(ChatExecuteCommandMsg{Name: "/cd", Args: cdShotTarget})
	settleCD(t, app, cmd)
	if app.cd == nil || !app.cd.yes {
		t.Fatal("the question did not open on yes for an available target")
	}
	_, cmd = app.Update(keyEnter)
	settleCD(t, app, cmd)
	if len(fake.moves) != 1 || fake.moves[0]["target"] != cdShotTarget || fake.moves[0]["transfer_id"] == "" {
		t.Fatalf("moves = %v", fake.moves)
	}
	if len(opened) != 1 || opened[0] != "vassago /home/ana/.albedo" {
		t.Fatalf("attached to %q", opened)
	}
	if app.cd != nil || app.ActiveSession.Moved == nil || !app.Chat.movedFailed {
		t.Fatal("a failed attach must close the box and leave the moved banner with its error")
	}
	banner := strings.Join(app.Chat.movedRows(120), "\n")
	for _, want := range []string{"moved to vassago", "/home/ana/.albedo", "connection refused"} {
		if !strings.Contains(banner, want) {
			t.Fatalf("banner lacks %q:\n%s", want, banner)
		}
	}
}

func TestCDNoMovesOnlyTheKernel(t *testing.T) {
	fake := &moveDaemon{}
	session := cdShotSession()
	app := NewAppModel(fake.serve(t), Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	defer app.Chat.Close()
	app.cd = newCDQuestion("a", cdShotTarget, nil)
	app.cd.checked(daemon.TransferPreflight{Available: true}, nil)
	app.Update(keyDown)
	_, cmd := app.Update(keyEnter)
	if app.cd != nil || cmd == nil {
		t.Fatal("no must close the box and move the session's folder")
	}
	if _, ok := cmd().(FolderMovedMsg); !ok {
		t.Fatal("no did not move the folder")
	}
	if len(fake.moves) != 0 {
		t.Fatal("no moved the session to the other daemon")
	}
}

func TestQuittingTheAttachedViewReturnsToTheSessionList(t *testing.T) {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := cdShotSession()
	app := NewAppModel(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	child := NewAppModel(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	child.nested = true
	app.attachedTo = &attachedApp{app: child, attachment: &attach.Attachment{}}
	_, cmd := app.Update(ChatQuitMsg{})
	msg := cmd()
	if _, ok := msg.(detachMsg); !ok {
		t.Fatalf("the attached view quit the program: %T", msg)
	}
	app.Update(msg)
	if app.attachedTo != nil || app.State != AppStateSessionPicker {
		t.Fatal("detaching must return to this daemon's session list")
	}
}
