// The event socket's router and transport faults need a controlled peer: a
// real daemon cannot be made to send malformed frames, drop its socket at a
// chosen batch, or outrun one consumer while another keeps up.
package daemon

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"albedo/cli/internal/daemon/websocket"
	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

// discardConn accepts the stop commands a router writes and counts them.
type discardConn struct {
	net.Conn

	stops map[string]int
	mu    sync.Mutex
}

func (c *discardConn) Write(p []byte) (int, error) {
	var command map[string]string
	if json.Unmarshal(p[2:], &command) == nil && command["type"] == "stop" {
		c.mu.Lock()
		c.stops[command["key"]]++
		c.mu.Unlock()
	}
	return len(p), nil
}
func (c *discardConn) SetWriteDeadline(time.Time) error { return nil }

func (c *discardConn) stopped() map[string]int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return maps.Clone(c.stops)
}

// modelFollow is what the router must have done with one follow's frames.
type modelFollow struct {
	outcome  string // "" while open, then "end", "behind", or a failure code
	queue    []string
	consumed int
	bytes    int
}

// The router delivers each follow's batches in order and in full until the
// follow ends, drops frames for keys it no longer follows, and ends a follow
// whose consumer leaves more than its bound queued, with a stop to the
// daemon. Batches queued before any ending are still consumed.
func TestEventRouterMatchesPerKeyQueueModel(t *testing.T) {
	property.Check(t, func(r *rapid.T) {
		peer := &discardConn{stops: map[string]int{}}
		// The server role leaves stop commands unmasked for the count.
		socket := &eventSocket{ws: websocket.NewConn(peer, nil, false), follows: map[string]*eventFollow{}}
		follows := map[string]*eventFollow{}
		model := map[string]*modelFollow{}
		keys := []string{"1", "2", "3"}
		serial := 0
		route := func(frame string) {
			if err := socket.route([]byte(frame)); err != nil {
				r.Fatalf("route %.80s: %v", frame, err)
			}
		}
		deliver := func(key string, size int) {
			serial++
			batch := fmt.Sprintf(`"%d%s"`, serial, strings.Repeat("x", size))
			route(`{"key":"` + key + `","batch":` + batch + `}`)
			current := model[key]
			if current == nil || current.outcome != "" {
				return
			}
			if len(current.queue)-current.consumed == followQueueBatches || current.bytes+len(batch) > followQueueBytes {
				current.outcome = "behind"
				return
			}
			current.queue = append(current.queue, batch)
			current.bytes += len(batch)
		}
		steps := rapid.IntRange(1, 60).Draw(r, "steps")
		for range steps {
			key := rapid.SampledFrom(keys).Draw(r, "key")
			switch rapid.IntRange(0, 6).Draw(r, "op") {
			case 0:
				if follows[key] == nil {
					follows[key] = &eventFollow{key: key, queue: make(chan []byte, followQueueBatches), done: make(chan struct{})}
					model[key] = &modelFollow{}
					socket.add(follows[key])
				}
			case 1:
				deliver(key, rapid.IntRange(0, 64).Draw(r, "size"))
			case 2:
				// Small batches reach the count bound, large ones the byte bound.
				size, most := rapid.IntRange(0, 8).Draw(r, "small"), followQueueBatches+2
				if rapid.Bool().Draw(r, "large") {
					size, most = rapid.IntRange(900_000, websocket.MessageLimit-64).Draw(r, "large size"), 6
				}
				for range rapid.IntRange(1, most).Draw(r, "burst") {
					deliver(key, size)
				}
			case 3:
				route(`{"key":"` + key + `","end":true}`)
				if current := model[key]; current != nil && current.outcome == "" {
					current.outcome = "end"
				}
			case 4:
				code := rapid.SampledFrom([]string{"session_not_found", "follow_limit"}).Draw(r, "code")
				route(`{"key":"` + key + `","failure":{"code":"` + code + `","detail":"refused"}}`)
				if current := model[key]; current != nil && current.outcome == "" {
					current.outcome = code
				}
			case 5:
				route(`{"type":"pong"}`)
			case 6:
				current := model[key]
				if current == nil || current.consumed == len(current.queue) {
					continue
				}
				batch, err := follows[key].next(context.Background())
				if string(batch) != current.queue[current.consumed] || err != nil {
					r.Fatalf("follow %s consumed %.20q, %v; want %.20q", key, batch, err, current.queue[current.consumed])
				}
				follows[key].queued.Add(-int64(len(batch)))
				current.bytes -= len(batch)
				current.consumed++
			}
		}
		// Let the stop writes the router started land.
		deadline := time.Now().Add(time.Second)
		for key, current := range model {
			want := 0
			if current.outcome == "behind" {
				want = 1
			}
			for peer.stopped()[key] != want && time.Now().Before(deadline) {
				time.Sleep(time.Millisecond)
			}
			if got := peer.stopped()[key]; got != want {
				r.Fatalf("follow %s (%s) sent %d stops, want %d", key, current.outcome, got, want)
			}
		}
		// A follow that should have ended but did not fails here, not hangs.
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		for key, current := range model {
			follow := follows[key]
			for _, want := range current.queue[current.consumed:] {
				batch, err := follow.next(ctx)
				if string(batch) != want || err != nil {
					r.Fatalf("follow %s drained %.20q, %v; want %.20q", key, batch, err, want)
				}
			}
			if current.outcome == "" {
				select {
				case <-follow.done:
					r.Fatalf("open follow %s ended: %v", key, follow.err)
				default:
				}
				continue
			}
			_, err := follow.next(ctx)
			if !outcomeMatches(current.outcome, err) {
				r.Fatalf("follow %s ended with %v, want %s", key, err, current.outcome)
			}
		}
	})
}

func outcomeMatches(outcome string, err error) bool {
	failure, ok := errors.AsType[*StreamError](err)
	switch outcome {
	case "end":
		return err == nil
	case "behind":
		return ok && failure.Kind == StreamTransient && errors.Is(err, errFollowBehind)
	case "follow_limit":
		api, isAPI := errors.AsType[*APIError](err)
		return ok && failure.Kind == StreamTransient && isAPI && api.Code == outcome
	default:
		api, isAPI := errors.AsType[*APIError](err)
		return ok && failure.Kind == StreamTerminal && isAPI && api.Code == outcome
	}
}

// scriptedDaemon is the daemon end of in-memory event sockets.
type scriptedDaemon struct {
	sockets chan *scriptedSocket
	dials   int
	mu      sync.Mutex
}

type scriptedSocket struct {
	ws       *websocket.Conn
	raw      net.Conn
	commands chan map[string]any
}

func newScriptedConnection(t *testing.T) (*Connection, *scriptedDaemon) {
	t.Helper()
	daemon := &scriptedDaemon{sockets: make(chan *scriptedSocket, 4)}
	conn := NewConnection(ConnectionSnapshot{Port: 1}, nil)
	conn.events.dial = func(context.Context, *Connection) (*websocket.Conn, error) {
		client, server := net.Pipe()
		socket := &scriptedSocket{ws: websocket.NewConn(server, bufio.NewReader(server), false), raw: server, commands: make(chan map[string]any, 256)}
		go func() {
			defer close(socket.commands)
			for {
				message, err := socket.ws.ReadMessage()
				if err != nil {
					return
				}
				var command map[string]any
				if json.Unmarshal(message, &command) != nil {
					t.Errorf("client sent %q", message)
				}
				socket.commands <- command
			}
		}()
		t.Cleanup(func() { _ = server.Close() })
		daemon.mu.Lock()
		daemon.dials++
		daemon.mu.Unlock()
		daemon.sockets <- socket
		return websocket.NewConn(client, bufio.NewReader(client), true), nil
	}
	return conn, daemon
}

func (d *scriptedDaemon) socket(t *testing.T) *scriptedSocket {
	t.Helper()
	select {
	case socket := <-d.sockets:
		return socket
	case <-time.After(10 * time.Second):
		t.Fatal("client never dialed")
		return nil
	}
}

func (s *scriptedSocket) command(t *testing.T) map[string]any {
	t.Helper()
	select {
	case command := <-s.commands:
		return command
	case <-time.After(10 * time.Second):
		t.Fatal("client sent no command")
		return nil
	}
}

func (s *scriptedSocket) send(t *testing.T, key any, batch map[string]any) {
	t.Helper()
	encoded, err := json.Marshal(map[string]any{"key": key, "batch": batch})
	if err != nil {
		t.Fatal(err)
	}
	if err := s.ws.WriteText(encoded); err != nil {
		t.Errorf("send: %v", err)
	}
}

func resetBatch(id string) map[string]any {
	return map[string]any{"generation": generationA, "cursor": 1, "snapshot": canonicalSession(id, generationA, 0), "events": []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}, canonicalText(1, "hello")}}
}

func textBatch(cursor int64) map[string]any {
	return map[string]any{"generation": generationA, "cursor": cursor, "events": []any{canonicalText(cursor, fmt.Sprintf("text %d", cursor))}}
}

var readyBatch = map[string]any{"events": []any{map[string]any{"type": "ready", "data": map[string]any{}}, map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}}

type streamResult struct {
	err   error
	texts []string
}

func streamChat(ctx context.Context, client *ChatClient, block <-chan struct{}) <-chan streamResult {
	done := make(chan streamResult, 1)
	go func() {
		var texts []string
		err := client.Stream(ctx, 0, func(event StreamEvent) error {
			if event.Type == EventText {
				texts = append(texts, event.Text)
				if block != nil {
					<-block
					block = nil
				}
			}
			return nil
		})
		done <- streamResult{err: err, texts: texts}
	}()
	return done
}

func awaitResult(t *testing.T, done <-chan streamResult) streamResult {
	t.Helper()
	select {
	case result := <-done:
		return result
	case <-time.After(10 * time.Second):
		t.Fatal("follow never ended")
		return streamResult{}
	}
}

type eventWaitContext struct {
	context.Context

	onDone func()
}

func (c *eventWaitContext) Done() <-chan struct{} {
	c.onDone()
	return c.Context.Done()
}

func TestCanceledFollowsDoNotSubscribe(t *testing.T) {
	conn, daemon := newScriptedConnection(t)
	started, proceed := make(chan struct{}), make(chan struct{})
	markStarted := sync.OnceFunc(func() { close(started) })
	dial := conn.events.dial
	conn.events.dial = func(ctx context.Context, c *Connection) (*websocket.Conn, error) {
		markStarted()
		select {
		case <-proceed:
			return dial(ctx, c)
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}

	active, stop := context.WithCancel(t.Context())
	defer stop()
	first := streamChat(active, NewChatClient(conn, "first"), nil)
	<-started

	queued, cancelQueued := context.WithCancel(t.Context())
	defer cancelQueued()
	waiting := make(chan struct{})
	waiter := streamChat(&eventWaitContext{
		Context: queued,
		onDone:  sync.OnceFunc(func() { close(waiting) }),
	}, NewChatClient(conn, "queued"), nil)
	select {
	case <-waiting:
	case <-time.After(10 * time.Second):
		t.Fatal("queued follow never checked for cancellation")
	}
	cancelQueued()
	result := awaitResult(t, waiter)
	close(proceed)
	if !errors.Is(result.err, context.Canceled) {
		t.Fatalf("queued follow ended with %v, want context canceled", result.err)
	}

	socket := daemon.socket(t)
	if command := socket.command(t); command["session_id"] != "first" {
		t.Fatalf("first subscribe: %v", command)
	}
	reuse, cancelReuse := context.WithCancel(t.Context())
	cancelReuse()
	result = awaitResult(t, streamChat(reuse, NewChatClient(conn, "reuse"), nil))
	if !errors.Is(result.err, context.Canceled) {
		t.Fatalf("follow on existing socket ended with %v, want context canceled", result.err)
	}

	second := streamChat(active, NewChatClient(conn, "second"), nil)
	if command := socket.command(t); command["session_id"] != "second" {
		t.Fatalf("next subscribe: %v, want the second live follow", command)
	}
	stop()
	awaitResult(t, first)
	awaitResult(t, second)
}

// Losing the socket ends every follow on it as transient, and each resumes
// on a new socket from the last batch it fully consumed.
func TestSocketLossResumesEveryFollowFromItsCursor(t *testing.T) {
	conn, daemon := newScriptedConnection(t)
	clients := map[string]*ChatClient{"a": NewChatClient(conn, "a"), "b": NewChatClient(conn, "b")}
	results := map[string]<-chan streamResult{}
	socket := (*scriptedSocket)(nil)
	keys := map[string]any{}
	for _, id := range []string{"a", "b"} {
		results[id] = streamChat(t.Context(), clients[id], nil)
		if socket == nil {
			socket = daemon.socket(t)
		}
		command := socket.command(t)
		if command["type"] != "session" || command["session_id"] != id || command["after_seq"] != nil {
			t.Fatalf("first subscribe for %s: %v", id, command)
		}
		keys[id] = command["key"]
		socket.send(t, keys[id], resetBatch(id))
	}
	socket.send(t, keys["a"], textBatch(2))
	// The text batch is consumed once the follow's queue is empty again.
	deadline := time.Now().Add(5 * time.Second)
	for clients["a"].cursorSequence() != 2 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	_ = socket.raw.Close()
	for id, done := range results {
		result := awaitResult(t, done)
		if failure, ok := errors.AsType[*StreamError](result.err); !ok || failure.Kind != StreamTransient {
			t.Fatalf("follow %s ended with %v, want transient", id, result.err)
		}
	}
	want := map[string]float64{"a": 2, "b": 1}
	for _, id := range []string{"a", "b"} {
		results[id] = streamChat(t.Context(), clients[id], nil)
		if id == "a" {
			socket = daemon.socket(t)
		}
		command := socket.command(t)
		if command["session_id"] != id || command["after_generation"] != generationA || command["after_seq"] != want[id] {
			t.Fatalf("resubscribe for %s lost its cursor: %v", id, command)
		}
	}
	daemon.mu.Lock()
	defer daemon.mu.Unlock()
	if daemon.dials != 2 {
		t.Fatalf("dialed %d sockets, want 2", daemon.dials)
	}
}

func (c *ChatClient) cursorSequence() int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.afterSeq
}

// A malformed daemon frame ends every follow on the socket as a protocol
// failure, and the next follow dials a new socket.
func TestMalformedFrameEndsEveryFollowAsProtocolFailure(t *testing.T) {
	text := func(message string) []byte { return append([]byte{0x81, byte(len(message) & 0x7f)}, message...) }
	for name, frame := range map[string][]byte{
		"not JSON":             text("{x}"),
		"no key":               text(`{"end":true}`),
		"batch and end":        text(`{"key":"1","batch":{},"end":true}`),
		"failure without code": text(`{"key":"1","failure":{"detail":"x"}}`),
		"binary frame":         {0x82, 0x00},
	} {
		t.Run(name, func(t *testing.T) {
			conn, daemon := newScriptedConnection(t)
			chat := streamChat(t.Context(), NewChatClient(conn, "a"), nil)
			socket := daemon.socket(t)
			chatKey := socket.command(t)["key"]
			socket.send(t, chatKey, resetBatch("a"))
			agents := make(chan error, 1)
			go func() {
				agents <- StreamAgents(t.Context(), conn, func([]AgentEvent) error { return nil })
			}()
			socket.send(t, socket.command(t)["key"], readyBatch)
			if _, err := socket.raw.Write(frame); err != nil {
				t.Fatal(err)
			}
			result := awaitResult(t, chat)
			var agentsErr error
			select {
			case agentsErr = <-agents:
			case <-time.After(10 * time.Second):
				t.Fatal("collection follow never ended")
			}
			for _, err := range []error{result.err, agentsErr} {
				if failure, ok := errors.AsType[*StreamError](err); !ok || failure.Kind != StreamProtocol {
					t.Fatalf("follow ended with %v, want a protocol failure", err)
				}
			}
			go func() { _ = StreamAgents(t.Context(), conn, func([]AgentEvent) error { return nil }) }()
			daemon.socket(t)
		})
	}
}

// A consumer that stops reading fills only its own queue: other follows on
// the socket keep receiving, and the slow follow ends after consuming what
// it queued, then resumes from there.
func TestSlowFollowFallsBehindWithoutBlockingOthers(t *testing.T) {
	conn, daemon := newScriptedConnection(t)
	release := make(chan struct{})
	slow := NewChatClient(conn, "slow")
	slowDone := streamChat(t.Context(), slow, release)
	socket := daemon.socket(t)
	slowKey := socket.command(t)["key"]
	socket.send(t, slowKey, resetBatch("slow"))

	fastBatches := make(chan []AgentEvent, 4)
	go func() {
		_ = StreamAgents(t.Context(), conn, func(batch []AgentEvent) error { fastBatches <- batch; return nil })
	}()
	fastKey := socket.command(t)["key"]
	socket.send(t, fastKey, readyBatch)
	<-fastBatches

	// The slow consumer holds its first batch while the daemon sends more
	// than its queue holds.
	last := int64(1)
	for range followQueueBatches + 1 {
		last++
		socket.send(t, slowKey, textBatch(last))
	}
	socket.send(t, fastKey, map[string]any{"events": []any{map[string]any{"type": "invalidate", "data": map[string]any{"urls": []any{"/sessions/fast"}, "session_ids": []any{"fast"}, "scope_dirty": false}}}})
	select {
	case <-fastBatches:
	case <-time.After(10 * time.Second):
		t.Fatal("a slow follow blocked another follow on its socket")
	}
	if stop := socket.command(t); stop["type"] != "stop" || stop["key"] != slowKey {
		t.Fatalf("overflow sent %v, want a stop for the slow follow", stop)
	}
	close(release)
	result := awaitResult(t, slowDone)
	if !errors.Is(result.err, errFollowBehind) {
		t.Fatalf("slow follow ended with %v, want it behind", result.err)
	}
	queued := int64(1 + followQueueBatches)
	if len(result.texts) != int(queued) || slow.cursorSequence() != queued {
		t.Fatalf("slow follow consumed %d texts to cursor %d, want %d", len(result.texts), slow.cursorSequence(), queued)
	}
	streamChat(t.Context(), slow, nil)
	if resume := socket.command(t); resume["after_seq"] != float64(queued) {
		t.Fatalf("slow follow resumed with %v, want cursor %d", resume, queued)
	}
}
