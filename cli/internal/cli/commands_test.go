// Writer failures, especially Cobra help's void callback, must reach callers.
// Concurrent executions must not mutate their shared terminal dependency.
// A process E2E cannot inject streams or share services between executions.
package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/storage"
	"albedo/cli/internal/terminal"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

type failingWriter struct{ err error }

func (w failingWriter) Write([]byte) (int, error) { return 0, w.err }
func TestOutputFailuresReachExecute(t *testing.T) {
	failure := errors.New("output unavailable")
	err := Execute(t.Context(), []string{"--help"}, Dependencies{}, Streams{In: strings.NewReader(""), Out: failingWriter{failure}, Err: io.Discard})
	if !errors.Is(err, failure) {
		t.Fatalf("help swallowed write failure: %v", err)
	}
}

func TestConcurrentExecutionsKeepTerminalStreams(t *testing.T) {
	input := strings.NewReader("original input")
	term := &terminal.Service{In: input, Out: io.Discard, Err: io.Discard}
	deps := Dependencies{Terminal: term}
	var executions sync.WaitGroup
	for range 4 {
		executions.Go(func() {
			for range 20 {
				var output strings.Builder
				streams := Streams{In: strings.NewReader(""), Out: &output, Err: io.Discard}
				if err := Execute(t.Context(), []string{"--help"}, deps, streams); err != nil {
					t.Error(err)
				}
				if output.Len() == 0 {
					t.Error("help did not reach the invocation's output")
				}
			}
		})
	}
	executions.Wait()
	if term.In != input || term.Out != io.Discard || term.Err != io.Discard {
		t.Fatal("executions changed the shared terminal streams")
	}
}

// Cobra must reject invalid access intent before even obtaining a connection.
// E2E cannot observe an attempted lazy connection when parsing should fail.

func TestCyberAccessFlagsRejectBeforeConnection(t *testing.T) {
	for _, args := range [][]string{
		{"--cyber-access=daybreak_blue"},
		{"--ephemeral"},
		{"--prompt=x", "--session=existing", "--ephemeral"},
		{"--prompt=x", "--cyber-access=daybreak_red"},
		{"--prompt=x", "--cyber-access="},
		{"--prompt=x", "--cyber-access=blue"},
		{"new", "--cyber-access=daybreak_red"},
		{"new", "--cyber-access="},
		{"resume", "some-id", "--cyber-access=standard"},
	} {
		calls := 0
		deps := Dependencies{Application: &app.Service{Connect: func(context.Context) (*daemon.Connection, error) {
			calls++
			return nil, errors.New("unexpected connection")
		}}}
		command := NewRoot
		if args[0] == "new" || args[0] == "resume" {
			command = TUIRoot
		}
		err := ExecuteComponent(t.Context(), command, args, deps, Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard})
		if err == nil || calls != 0 {
			t.Fatalf("%v: err=%v connections=%d", args, err, calls)
		}
	}
}

func TestListedIDDistinguishesArchivedRoot(t *testing.T) {
	ids := []string{"019c1234-5678-7000-8000-000000000001", "019c1234-5680-7000-8000-000000000002"}
	peer := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/sessions" {
			t.Errorf("unexpected request %s", r.URL)
			http.NotFound(w, r)
			return
		}
		var items []any
		for i, id := range ids {
			row := testwire.Session(id, testwire.GenerationA, 0)
			row["preferences"].(map[string]any)["archived"] = i == 1
			items = append(items, row)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"items": items, "next": nil})
	}))
	defer peer.Close()
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: peer.Listener.Addr().(*net.TCPAddr).Port}, nil)
	deps := Dependencies{Application: &app.Service{Connect: func(context.Context) (*daemon.Connection, error) { return conn, nil }}}
	var out strings.Builder
	if err := Execute(t.Context(), []string{"sessions"}, deps, Streams{Out: &out, Err: io.Discard}); err != nil {
		t.Fatal(err)
	}
	rows := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(rows) != 2 {
		t.Fatal(rows)
	}
	printed := strings.Fields(rows[1])[0]
	if !strings.HasPrefix(ids[0], printed) || strings.HasPrefix(ids[1], printed) {
		t.Fatalf("printed %q for active %s with archived %s", printed, ids[0], ids[1])
	}
}

// Controlled peers return unsupported or malformed reports, and cancellation
// can interrupt a read. None of these failures may fall back to local storage.

func TestStorageCommandKeepsOnlineFailuresWithoutLocalFallback(t *testing.T) {
	for _, scenario := range []struct {
		name, body string
	}{
		{name: "unsupported"},
		{name: "malformed", body: `{"database":12}`},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			home := filepath.Join(t.TempDir(), "unreadable")
			if err := os.WriteFile(home, []byte("not a directory"), 0o600); err != nil {
				t.Fatal(err)
			}
			reportCalls := 0
			// The malformed case answers a report no daemon sends, on purpose.
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/server" {
					var resource map[string]any
					_ = json.Unmarshal([]byte(testwire.Server), &resource)
					capabilities := resource["capabilities"].(map[string]any)
					delete(capabilities, "storage_report")
					if scenario.name != "unsupported" {
						capabilities["storage_report"] = 1
					}
					_ = json.NewEncoder(w).Encode(resource)
					return
				}
				reportCalls++
				if scenario.name == "unsupported" {
					w.WriteHeader(http.StatusNotFound)
					_, _ = w.Write([]byte(`{"code":"not_found","detail":"Storage is unavailable"}`))
					return
				}
				_, _ = w.Write([]byte(scenario.body))
			}))
			defer server.Close()
			conn, attachErr := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
			if attachErr != nil {
				t.Fatal(attachErr)
			}
			defer conn.HTTPClient().CloseIdleConnections()
			application := &app.Service{Connect: func(context.Context) (*daemon.Connection, error) {
				t.Fatal("unexpected launch")
				return nil, errors.New("unexpected launch")
			}, Existing: func(context.Context) (*daemon.Connection, error) { return conn, nil }}
			var output bytes.Buffer
			err := Execute(t.Context(), []string{"storage", "--json"}, Dependencies{Application: application, Storage: &storage.Service{Home: home, Now: func() time.Time { return time.Unix(1_750_000_000, 0) }}}, Streams{In: bytes.NewReader(nil), Out: &output, Err: io.Discard})
			if err == nil || output.Len() != 0 {
				t.Fatalf("failure delivered a report: %v %s", err, output.Bytes())
			}
			switch scenario.name {
			case "unsupported":
				if _, ok := errors.AsType[*daemon.UpgradeRequiredError](err); !ok {
					t.Fatalf("lost capability failure: %v", err)
				}
			case "malformed":
				if _, ok := errors.AsType[*daemon.ProtocolError](err); !ok {
					t.Fatalf("lost protocol failure: %v", err)
				}
			}
			if scenario.name == "unsupported" && reportCalls != 0 {
				t.Fatalf("dispatched unsupported report %d times", reportCalls)
			}
		})
	}
}

func TestStorageCommandCancellationDoesNotInspectLocalStorage(t *testing.T) {
	started := make(chan struct{})
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(testwire.Server))
			return
		}
		close(started)
		<-r.Context().Done()
	}))
	defer server.Close()
	conn, attachErr := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if attachErr != nil {
		t.Fatal(attachErr)
	}
	defer conn.HTTPClient().CloseIdleConnections()
	home := filepath.Join(t.TempDir(), "not-a-directory")
	if err := os.WriteFile(home, []byte("unreadable storage"), 0o600); err != nil {
		t.Fatal(err)
	}
	application := &app.Service{Existing: func(ctx context.Context) (*daemon.Connection, error) { return conn, ctx.Err() }}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan error, 1)
	var output bytes.Buffer
	go func() {
		done <- Execute(ctx, []string{"storage", "--json"}, Dependencies{Application: application, Storage: &storage.Service{Home: home, Now: func() time.Time { return time.Unix(1_750_000_000, 0) }}}, Streams{In: bytes.NewReader(nil), Out: &output, Err: io.Discard})
	}()
	select {
	case <-started:
	case <-time.After(30 * time.Second):
		t.Fatal("report request never started")
	}
	cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) || output.Len() != 0 {
			t.Fatalf("cancellation lost or returned a report: %v %s", err, output.Bytes())
		}
	case <-time.After(30 * time.Second):
		t.Fatal("storage report did not stop after cancellation")
	}
}

// Deleting a session reaches the daemon only after approval: --yes, or a yes
// typed at a terminal. Without a terminal and without --yes the command fails
// and deletes nothing.
func TestSessionPruneDeletesOnlyAfterApproval(t *testing.T) {
	const id = "019c1234-5678-7000-8000-000000000001"
	answers := map[string]bool{"y\n": true, "YES\n": true, "n\n": false, "\n": false, "": false, "maybe\n": false}
	typed := slices.Sorted(maps.Keys(answers))
	home := t.TempDir()
	property.Check(t, func(r *rapid.T) {
		yes := rapid.Bool().Draw(r, "yes")
		capable := rapid.Bool().Draw(r, "terminal")
		answer := rapid.SampledFrom(typed).Draw(r, "answer")
		var deleted [][]string
		store := &storage.Service{
			Home: home, Now: func() time.Time { return time.Unix(1_750_000_000, 0) },
			OnlineReport: func(context.Context) (*daemon.StorageReport, error) {
				return &daemon.StorageReport{DB: daemon.StorageDatabase{Sessions: []daemon.StorageSession{{ID: id}}}}, nil
			},
			DeleteSessions: func(_ context.Context, ids []string) error {
				deleted = append(deleted, ids)
				return nil
			},
		}
		args := []string{"storage", "prune", "--session", id}
		if yes {
			args = append(args, "--yes")
		}
		err := Execute(context.Background(), args, Dependencies{Storage: store, Terminal: &terminal.Service{Capable: capable}}, Streams{In: strings.NewReader(answer), Out: &bytes.Buffer{}, Err: io.Discard})
		approved := yes || (capable && answers[answer])
		if approved != (len(deleted) == 1) || len(deleted) > 1 {
			r.Fatalf("approved=%v deleted=%v err=%v", approved, deleted, err)
		}
		if approved && deleted[0][0] != id {
			r.Fatalf("deleted %v, want %s", deleted, id)
		}
		if (err != nil) != (!yes && !capable) {
			r.Fatalf("unexpected result for yes=%v terminal=%v: %v", yes, capable, err)
		}
	})
}

type stalledPhotonStatus struct{ attempts int }

func (s *stalledPhotonStatus) RoundTrip(req *http.Request) (*http.Response, error) {
	s.attempts++
	<-req.Context().Done()
	return nil, req.Context().Err()
}

func TestPhotonSetupDeadlineDuringStatusRead(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 12345}, nil)
		transport := &stalledPhotonStatus{}
		conn.HTTPClient().Transport = transport
		start := time.Now()
		err := waitForPhoton(context.Background(), conn, photonPairing{Session: "paired"})
		if err == nil || !strings.Contains(err.Error(), "albedo photon status") {
			t.Fatalf("expected instructions for checking the saved pairing, got %v", err)
		}
		if transport.attempts < 2 || time.Since(start) != 30*time.Second {
			t.Fatalf("readiness wait ended after %d attempts in %s", transport.attempts, time.Since(start))
		}
	})
}

func TestPhotonCredentialsStayOnOriginalHost(t *testing.T) {
	var leaked bool
	other := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { leaked = true }))
	defer other.Close()
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL, http.StatusTemporaryRedirect)
	}))
	defer origin.Close()
	_, err := photonJSON(t.Context(), origin.URL, "/projects/one/users/", "Basic private", nil)
	if err == nil || leaked {
		t.Fatalf("redirect returned %v, followed: %t", err, leaked)
	}
}

// TestProxyServingArgsKeepTheBodyLimit checks that a background start and the
// login service relaunch the proxy with the limit it was given, and with no
// limit flag when none was set.
func TestProxyServingArgsKeepTheBodyLimit(t *testing.T) {
	cases := []struct {
		serving proxyServing
		want    []string
	}{
		{proxyServing{}, nil},
		{proxyServing{quiet: true}, []string{"--quiet"}},
		{proxyServing{maxBody: 1_000_000}, []string{"--max-request-bytes", "1000000"}},
		{proxyServing{quiet: true, maxBody: 5}, []string{"--quiet", "--max-request-bytes", "5"}},
	}
	for _, tc := range cases {
		if got := tc.serving.args(); !slices.Equal(got, tc.want) {
			t.Errorf("%+v args = %q, want %q", tc.serving, got, tc.want)
		}
	}
}
