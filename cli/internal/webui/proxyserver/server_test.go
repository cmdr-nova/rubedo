package proxyserver

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/webui"
)

type testUpstream struct {
	port int
}

func (u testUpstream) Snapshot() daemon.ConnectionSnapshot {
	return daemon.ConnectionSnapshot{Port: u.port, Token: "daemon-token"}
}
func (u testUpstream) Follow(context.Context) error { return nil }

func proxyTestServer(t *testing.T, output io.Writer, handler http.Handler) *httptest.Server {
	t.Helper()
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	key := strings.Repeat("a", 48)
	if err := os.WriteFile(filepath.Join(home, "proxy-key"), []byte(key), 0o600); err != nil {
		t.Fatal(err)
	}
	upstream := httptest.NewServer(handler)
	t.Cleanup(upstream.Close)
	_, portText, err := net.SplitHostPort(strings.TrimPrefix(upstream.URL, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	var port int
	if _, err := fmt.Sscan(portText, &port); err != nil {
		t.Fatal(err)
	}
	server := New(testUpstream{port: port}, output)
	return httptest.NewServer(server)
}

func TestProxyAcceptsAndStripsAPIKey(t *testing.T) {
	var gotAPIKey, gotAuthorization string
	proxy := proxyTestServer(t, nil, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAPIKey = r.Header.Get("X-Api-Key")
		gotAuthorization = r.Header.Get("Authorization")
		w.WriteHeader(http.StatusNoContent)
	}))
	defer proxy.Close()

	req, _ := http.NewRequestWithContext(t.Context(), http.MethodGet, proxy.URL+"/v1/models", http.NoBody)
	req.Header.Set("X-Api-Key", strings.Repeat("a", 48))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("status = %d", resp.StatusCode)
	}
	if gotAPIKey != "" {
		t.Fatalf("x-api-key forwarded: %q", gotAPIKey)
	}
	if gotAuthorization != "Bearer daemon-token" {
		t.Fatalf("authorization = %q", gotAuthorization)
	}
}

func TestProxyRoutesAndMethods(t *testing.T) {
	cases := []struct {
		path, method, allow string
		status              int
	}{
		{"/v1/models", http.MethodPost, "GET", http.StatusMethodNotAllowed},
		{"/v1/files", http.MethodDelete, "GET, POST", http.StatusMethodNotAllowed},
		{"/v1/files/a-b_2", http.MethodPost, "GET, DELETE", http.StatusMethodNotAllowed},
		{"/v1/files/a/b", http.MethodGet, "", http.StatusNotFound},
		{"/v1/messages", http.MethodGet, "POST", http.StatusMethodNotAllowed},
		{"/v1/responses", http.MethodGet, "POST", http.StatusMethodNotAllowed},
		{"/v1/responses/resp_1", http.MethodGet, "", http.StatusNotFound},
	}
	for _, tc := range cases {
		t.Run(tc.path+"/"+tc.method, func(t *testing.T) {
			proxy := proxyTestServer(t, nil, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusNoContent) }))
			defer proxy.Close()
			req, _ := http.NewRequestWithContext(t.Context(), tc.method, proxy.URL+tc.path, http.NoBody)
			req.Header.Set("Authorization", "Bearer "+strings.Repeat("a", 48))
			resp, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = resp.Body.Close() }()
			if resp.StatusCode != tc.status {
				t.Fatalf("status = %d, want %d", resp.StatusCode, tc.status)
			}
			if got := resp.Header.Get("Allow"); got != tc.allow {
				t.Fatalf("allow = %q, want %q", got, tc.allow)
			}
		})
	}
}

// TestProxyAnswersOversizedBodiesBeforeClosing checks that a client which
// writes its whole body before reading, as Erlang's and most API clients do,
// reads the 413 instead of a reset connection, whether the body declares its
// length or arrives chunked and whether the request log is on.
func TestProxyAnswersOversizedBodiesBeforeClosing(t *testing.T) {
	for _, logger := range []bool{false, true} {
		for _, chunked := range []bool{false, true} {
			t.Run(fmt.Sprintf("logger=%v/chunked=%v", logger, chunked), func(t *testing.T) {
				var output io.Writer
				if logger {
					output = io.Discard
				}
				proxy := proxyTestServer(t, output, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					t.Errorf("the daemon received an oversized body")
					w.WriteHeader(http.StatusNoContent)
				}))
				defer proxy.Close()
				proxy.Config.Handler.(*Server).LimitBodies(1 << 20)
				// Past the limit and past what the sockets buffer, within the drain.
				response := writeThenRead(t, proxy.URL, 3<<20, chunked)
				defer func() { _ = response.Body.Close() }()
				assertTooLarge(t, response)
			})
		}
	}
}

// TestProxyForwardsAnyBodyWithoutALimit checks that a body over the 32 MB the
// front once capped reaches the daemon whole when no limit is set.
func TestProxyForwardsAnyBodyWithoutALimit(t *testing.T) {
	const size = 33_000_000
	for _, logger := range []bool{false, true} {
		for _, chunked := range []bool{false, true} {
			t.Run(fmt.Sprintf("logger=%v/chunked=%v", logger, chunked), func(t *testing.T) {
				var output io.Writer
				if logger {
					output = io.Discard
				}
				var received int64
				proxy := proxyTestServer(t, output, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					received, _ = io.Copy(io.Discard, r.Body)
					w.WriteHeader(http.StatusNoContent)
				}))
				defer proxy.Close()
				response := writeThenRead(t, proxy.URL, size, chunked)
				defer func() { _ = response.Body.Close() }()
				if response.StatusCode != http.StatusNoContent || received < size {
					t.Fatalf("status = %d, daemon received %d bytes", response.StatusCode, received)
				}
			})
		}
	}
}

// writeThenRead sends a POST /v1/messages with a body of size bytes over a raw
// connection, all of it before reading the response.
func writeThenRead(t *testing.T, base string, size int, chunked bool) *http.Response {
	t.Helper()
	var dialer net.Dialer
	conn, err := dialer.DialContext(t.Context(), "tcp", strings.TrimPrefix(base, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	head := "POST /v1/messages HTTP/1.1\r\nHost: " + strings.TrimPrefix(base, "http://") + "\r\nAuthorization: Bearer " + strings.Repeat("a", 48) + "\r\nContent-Type: application/json\r\n"
	var body bytes.Buffer
	if chunked {
		head += "Transfer-Encoding: chunked\r\n\r\n"
		for sent := 0; sent < size; sent += 1 << 20 {
			fmt.Fprintf(&body, "%x\r\n%s\r\n", 1<<20, bytes.Repeat([]byte("x"), 1<<20))
		}
		body.WriteString("0\r\n\r\n")
	} else {
		head += fmt.Sprintf("Content-Length: %d\r\n\r\n", size)
		body.Write(bytes.Repeat([]byte("x"), size))
	}
	if _, err = io.WriteString(conn, head); err != nil {
		t.Fatal(err)
	}
	if _, err = conn.Write(body.Bytes()); err != nil {
		t.Fatalf("writing the body: %v", err)
	}
	response, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		t.Fatalf("reading the response: %v", err)
	}
	return response
}

func assertTooLarge(t *testing.T, response *http.Response) {
	t.Helper()
	if response.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("status = %d", response.StatusCode)
	}
	var body struct {
		Type  string `json:"type"`
		Error struct {
			Type    string `json:"type"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.NewDecoder(response.Body).Decode(&body); err != nil {
		t.Fatal(err)
	}
	if body.Type != "error" || body.Error.Type != "request_too_large" || body.Error.Message == "" {
		t.Fatalf("error = %#v", body)
	}
}

var _ webui.Upstream = testUpstream{}
