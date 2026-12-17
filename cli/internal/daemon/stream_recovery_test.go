// Hanging handshake refusals and socket loss after delivery require controlled
// peers; real daemon events cannot reliably force these transport boundaries.
package daemon

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"albedo/cli/internal/testutil/testwire"
)

type streamCaller struct {
	start func(context.Context, *Connection, func() error) error
	name  string
}

func streamCallers() []streamCaller {
	return []streamCaller{
		{name: "agents", start: func(ctx context.Context, conn *Connection, deliver func() error) error {
			return StreamAgents(ctx, conn, func(_ []AgentEvent) error { return deliver() })
		}},
		{name: "chat", start: func(ctx context.Context, conn *Connection, deliver func() error) error {
			return NewChatClient(conn, "test").Stream(ctx, 0, func(event StreamEvent) error {
				if event.Type == EventText {
					return deliver()
				}
				return nil
			})
		}},
	}
}

func TestStreamAuthenticationRecoveryBeforeDelivery(t *testing.T) {
	for _, caller := range streamCallers() {
		t.Run(caller.name, func(t *testing.T) {
			for _, test := range []struct {
				name, token string
				marked      bool
				requests    int32
			}{
				{name: "changed credentials", token: "new", marked: true, requests: 2},
				{name: "unchanged credentials", token: "old", marked: true, requests: 1},
				{name: "unmarked refusal", token: "new", requests: 1},
			} {
				t.Run(test.name, func(t *testing.T) {
					var requests atomic.Int32
					var deliveries atomic.Int32
					follows := testwire.Events(http.NotFoundHandler(), func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
						if cmd.Auth != "Bearer new" {
							t.Error("stream reused old credentials")
						}
						stream.Initial(caller.name)
					})
					server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
						if request.URL.Path == "/server" {
							_, _ = writer.Write([]byte(readyServer))
							return
						}
						if requests.Add(1) > 1 {
							follows.ServeHTTP(writer, request)
							return
						}
						if test.marked {
							writer.Header().Set("WWW-Authenticate", "Bearer")
							writer.WriteHeader(http.StatusUnauthorized)
						} else {
							writer.WriteHeader(http.StatusForbidden)
						}
						if caller.name == "chat" {
							if test.marked {
								_, _ = writer.Write([]byte(`{"code":"authentication_required"}`))
							} else {
								_, _ = writer.Write([]byte(`{"detail":"denied"}`))
							}
							return
						}
						// The refusal's status must classify it without
						// waiting for a body that never finishes.
						writer.(http.Flusher).Flush()
						<-request.Context().Done()
					}))
					defer server.Close()

					snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: test.token, Version: ProtocolVersion}
					replacement := snapshot
					snapshot.Token = "old"
					conn := NewConnection(snapshot, func(context.Context) (ConnectionSnapshot, error) { return replacement, nil })
					defer conn.HTTPClient().CloseIdleConnections()
					ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
					defer cancel()
					streamErr := caller.start(ctx, conn, func() error { deliveries.Add(1); return nil })
					if errors.Is(streamErr, context.DeadlineExceeded) {
						t.Fatalf("stream waited for unfinished refusal body: %v", streamErr)
					}
					if requests.Load() != test.requests {
						t.Fatalf("got %d handshakes, expected %d", requests.Load(), test.requests)
					}
					if test.requests == 2 {
						if streamErr != nil || deliveries.Load() != 1 {
							t.Fatalf("stream failed recovery: %v deliveries=%d", streamErr, deliveries.Load())
						}
					} else {
						failure, ok := errors.AsType[*APIError](streamErr)
						expectedStatus := http.StatusForbidden
						if test.marked {
							expectedStatus = http.StatusUnauthorized
						}
						if !ok || failure.StatusCode != expectedStatus || deliveries.Load() != 0 {
							t.Fatalf("refusal changed: %v deliveries=%d", streamErr, deliveries.Load())
						}
					}
				})
			}
		})
	}
}

func TestAcceptedStreamIsNeverReplayed(t *testing.T) {
	for _, caller := range streamCallers() {
		t.Run(caller.name, func(t *testing.T) {
			for _, failure := range []string{"socket lost", "callback error"} {
				t.Run(failure, func(t *testing.T) {
					var requests atomic.Int32
					var deliveries atomic.Int32
					callbackFailure := errors.New("consumer stopped")
					server := httptest.NewServer(testwire.Events(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
						if request.URL.Path == "/server" {
							_, _ = writer.Write([]byte(readyServer))
							return
						}
						http.NotFound(writer, request)
					}), func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
						requests.Add(1)
						stream.Initial(caller.name)
						if failure == "socket lost" {
							stream.Abort()
						}
					}))
					defer server.Close()
					snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}

					replacement := snapshot
					conn := NewConnection(snapshot, func(context.Context) (ConnectionSnapshot, error) { return replacement, nil })
					defer conn.HTTPClient().CloseIdleConnections()
					ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
					defer cancel()
					streamErr := caller.start(ctx, conn, func() error {
						deliveries.Add(1)
						if failure == "callback error" {
							return callbackFailure
						}
						return nil
					})
					if failure == "callback error" && !errors.Is(streamErr, callbackFailure) {
						t.Fatalf("callback failure lost: %v", streamErr)
					}
					if failed, ok := errors.AsType[*StreamError](streamErr); failure == "socket lost" && (!ok || failed.Kind != StreamTransient) {
						t.Fatalf("socket loss is not transient: %v", streamErr)
					}
					if requests.Load() != 1 || deliveries.Load() != 1 {
						t.Fatalf("accepted stream replayed: requests=%d deliveries=%d", requests.Load(), deliveries.Load())
					}
				})
			}
		})
	}
}
