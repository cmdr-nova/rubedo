package localprompt

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"

	tea "charm.land/bubbletea/v2"
)

// compressionDaemon answers with the state in *status and records what it was
// told to do.
func compressionDaemon(t *testing.T, status *string) (*Compression, *[]string) {
	t.Helper()
	var chosen []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write(testwire.ServerWith("history_compression"))
			return
		}
		if r.Method == http.MethodPut {
			body, _ := io.ReadAll(r.Body)
			var said struct {
				Choice string `json:"choice"`
			}
			if err := json.Unmarshal(body, &said); err != nil {
				t.Error(err)
			}
			chosen = append(chosen, said.Choice)
			*status = map[string]string{"compress": daemon.HistoryRunning, "keep": daemon.HistoryKept}[said.Choice]
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status": *status, "old_bytes": 1 << 32, "percent": 42, "saved_bytes": 1 << 31, "failure": nil,
		})
	}))
	t.Cleanup(server.Close)
	conn, err := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	now := func(_ time.Duration, fn func(time.Time) tea.Msg) tea.Cmd {
		return func() tea.Msg { return fn(time.Time{}) }
	}
	return NewCompression(conn, now), &chosen
}

// step runs one command and takes in what it answers.
func step(t *testing.T, c *Compression, cmd tea.Cmd) (CompressionNews, tea.Cmd) {
	t.Helper()
	if cmd == nil {
		t.Fatal("nothing left to do")
	}
	return c.Update(cmd().(CompressionMsg))
}

func press(key string) tea.KeyPressMsg {
	if key == "esc" {
		return tea.KeyPressMsg{Code: tea.KeyEscape}
	}
	return tea.KeyPressMsg{Text: key, Code: rune(key[0])}
}

func TestCompressionRunsOnlyAfterYesAndTellsOfTheEnd(t *testing.T) {
	status := daemon.HistoryUndecided
	c, chosen := compressionDaemon(t, &status)
	_, next := step(t, c, c.Start())
	if !c.Pending() || next != nil || len(*chosen) != 0 {
		t.Fatalf("pending %v, asked for %v before an answer", c.Pending(), *chosen)
	}
	// A prompt's first letter is held back and answers nothing.
	if cmd, handled := c.Answer(press("h")); cmd != nil || !handled || !c.Pending() {
		t.Fatal("other typing answered the question")
	}
	cmd, _ := c.Answer(press("y"))
	_, next = step(t, c, cmd)
	if c.Pending() || strings.Join(*chosen, " ") != "compress" {
		t.Fatalf("pending %v, chose %v", c.Pending(), *chosen)
	}
	if rows := strings.Join(c.Rows(100), "\n"); !strings.Contains(rows, "42%") {
		t.Fatalf("no progress in %q", rows)
	}
	status = daemon.HistoryFinished
	_, next = step(t, c, next)
	news, next := step(t, c, next)
	if !strings.Contains(news.Notice, "2.0 GiB") || next != nil || c.Rows(100) != nil {
		t.Fatalf("ended with %+v and rows %v", news, c.Rows(100))
	}
}

func TestKeepingOldTranscriptsAndLater(t *testing.T) {
	for key, want := range map[string]string{"n": "keep", "esc": ""} {
		status := daemon.HistoryUndecided
		c, chosen := compressionDaemon(t, &status)
		step(t, c, c.Start())
		cmd, handled := c.Answer(press(key))
		if cmd != nil {
			step(t, c, cmd)
		}
		if !handled || c.Pending() || c.Rows(100) != nil || strings.Join(*chosen, " ") != want {
			t.Fatalf("%s: pending %v, chose %v", key, c.Pending(), *chosen)
		}
	}
}

// A client that opens after the end has nothing to tell, and one that opens
// while the daemon still measures asks again.
func TestCompressionEndsQuietlyForALaterClient(t *testing.T) {
	status := daemon.HistoryNone
	c, _ := compressionDaemon(t, &status)
	_, next := step(t, c, c.Start())
	status = daemon.HistoryFinished
	_, next = step(t, c, next)
	news, next := step(t, c, next)
	if news != (CompressionNews{}) || next != nil {
		t.Fatalf("told %+v", news)
	}
}
