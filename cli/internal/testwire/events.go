package testwire

import (
	"context"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"

	"albedo/cli/internal/daemon/websocket"
)

// FollowCommand is one subscription command sent on GET /events.
type FollowCommand struct {
	Key             string `json:"key"`
	Type            string `json:"type"`
	SessionID       string `json:"session_id"`
	Scope           string `json:"scope"`
	AfterGeneration string `json:"after_generation"`
	AfterSeq        *int64 `json:"after_seq"`
	Tail            *int64 `json:"tail"`
	Auth            string `json:"-"`
}

// FollowHandler serves one subscription on GET /events. Returning normally
// ends the follow with {key,end:true}; calling Fail or Abort ends it with a
// failure frame or a dropped socket instead.
type FollowHandler func(ctx context.Context, cmd FollowCommand, stream *FollowStream)

// FollowStream writes WebSocket frames for one follow subscription.
type FollowStream struct {
	socket  *eventSocket
	command FollowCommand
	quoted  string
	ended   atomic.Bool
}

// Batch marshals batch, checks it against SessionBatch or CollectionBatch when
// checked, and writes a {key,batch} frame on the socket.
func (s *FollowStream) Batch(batch any) {
	encoded, err := json.Marshal(batch)
	if err != nil {
		panic(err)
	}
	s.RawBatch(encoded)
}

// RawBatch checks raw against SessionBatch or CollectionBatch when checked, and
// writes a {key,batch} frame on the socket.
func (s *FollowStream) RawBatch(raw []byte) {
	if s.socket.check != nil {
		s.socket.check(s.command, raw)
	}
	_ = s.socket.ws.WriteText([]byte(`{"key":` + s.quoted + `,"batch":` + string(raw) + `}`))
}

// Initial writes the canonical initial batch for "chat" or "agents".
func (s *FollowStream) Initial(kind string) {
	if kind == "agents" {
		s.Batch(map[string]any{"events": []any{map[string]any{"type": "ready", "data": map[string]any{}}, map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}})
		return
	}
	id := s.command.SessionID
	if id == "" {
		id = "test"
	}
	s.Batch(map[string]any{"generation": GenerationA, "cursor": 1, "events": []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}, Text(1, "hello")}, "snapshot": Session(id, GenerationA, 0)})
}

// Fail writes a {key,failure:{code,detail}} frame and suppresses the trailing
// end frame.
func (s *FollowStream) Fail(code, detail string) {
	s.ended.Store(true)
	s.socket.send(map[string]any{"key": s.command.Key, "failure": map[string]string{"code": code, "detail": detail}})
}

// Abort drops the underlying WebSocket immediately, as a stopping daemon does.
func (s *FollowStream) Abort() {
	s.ended.Store(true)
	_ = s.socket.ws.NetConn().Close()
}

// Events serves the daemon's multiplexed GET /events socket in front of an HTTP
// handler. Any non-upgrade request passes through to next; each follow command
// invokes follow with its own [FollowStream].
func Events(next http.Handler, follow FollowHandler) http.Handler {
	return serveEvents(next, follow, nil)
}

// Events is [Events] with OpenAPI checks on both HTTP exchanges and WebSocket
// batches (SessionBatch / CollectionBatch).
func (checker *Checker) Events(next http.Handler, follow FollowHandler) http.Handler {
	return serveEvents(checker.Handler(next), follow, func(command FollowCommand, payload []byte) {
		schema := "CollectionBatch"
		if command.Type == "session" {
			schema = "SessionBatch"
		}
		var value any
		err := json.Unmarshal(payload, &value)
		if err == nil {
			err = checker.ValidateComponent(schema, value)
		}
		checker.record(http.MethodGet, "/events", err)
	})
}

func serveEvents(passthrough http.Handler, follow FollowHandler, check func(FollowCommand, []byte)) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/events" || !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
			passthrough.ServeHTTP(w, r)
			return
		}
		ws, ok := UpgradeEvents(w, r)
		if !ok {
			return
		}
		socket := &eventSocket{ws: ws, follow: follow, check: check, auth: r.Header.Get("Authorization"), follows: map[string]context.CancelFunc{}}
		socket.serve(context.WithoutCancel(r.Context()))
	})
}

// UpgradeEvents answers a WebSocket handshake and returns the server end, for
// a fake that writes event frames itself.
func UpgradeEvents(w http.ResponseWriter, r *http.Request) (*websocket.Conn, bool) {
	key := r.Header.Get("Sec-WebSocket-Key")
	if r.Header.Get("Sec-WebSocket-Version") != "13" || key == "" {
		http.Error(w, "bad handshake", http.StatusBadRequest)
		return nil, false
	}
	hijacker, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "cannot hijack", http.StatusInternalServerError)
		return nil, false
	}
	conn, buffered, err := hijacker.Hijack()
	if err != nil {
		return nil, false
	}
	_, err = conn.Write([]byte("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + websocket.AcceptKey(key) + "\r\n\r\n"))
	if err != nil {
		_ = conn.Close()
		return nil, false
	}
	return websocket.NewConn(conn, buffered.Reader, false), true
}

type eventSocket struct {
	ws      *websocket.Conn
	follow  FollowHandler
	check   func(FollowCommand, []byte)
	follows map[string]context.CancelFunc
	auth    string
	mu      sync.Mutex
}

func (s *eventSocket) serve(parent context.Context) {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	defer func() { _ = s.ws.NetConn().Close() }()
	for {
		message, err := s.ws.ReadMessage()
		if err != nil {
			return
		}
		var command FollowCommand
		if json.Unmarshal(message, &command) != nil {
			s.send(map[string]any{"key": "", "failure": map[string]string{"code": "invalid_request", "detail": "malformed command"}})
			continue
		}
		command.Auth = s.auth
		switch command.Type {
		case "ping":
			s.send(map[string]string{"type": "pong"})
		case "stop":
			s.release(command.Key)
		case "session", "sessions":
			s.release(command.Key)
			if s.follow == nil {
				s.send(map[string]any{"key": command.Key, "failure": map[string]string{"code": "not_implemented", "detail": "fake daemon serves no event follows"}})
				continue
			}
			followCtx, stop := context.WithCancel(ctx)
			s.mu.Lock()
			s.follows[command.Key] = stop
			s.mu.Unlock()
			go s.runFollow(followCtx, command)
		default:
			s.send(map[string]any{"key": command.Key, "failure": map[string]string{"code": "invalid_request", "detail": "unknown command"}})
		}
	}
}

func (s *eventSocket) release(key string) {
	s.mu.Lock()
	stop := s.follows[key]
	delete(s.follows, key)
	s.mu.Unlock()
	if stop != nil {
		stop()
	}
}

func (s *eventSocket) send(frame any) {
	encoded, err := json.Marshal(frame)
	if err == nil {
		_ = s.ws.WriteText(encoded)
	}
}

func (s *eventSocket) runFollow(ctx context.Context, command FollowCommand) {
	stream := &FollowStream{socket: s, command: command, quoted: strconv.Quote(command.Key)}
	s.follow(ctx, command, stream)
	if stream.ended.Load() {
		s.release(command.Key)
		return
	}
	s.mu.Lock()
	_, current := s.follows[command.Key]
	s.mu.Unlock()
	if ctx.Err() != nil && !current {
		s.send(map[string]any{"key": command.Key, "end": true})
		return
	}
	if ctx.Err() != nil {
		return
	}
	s.release(command.Key)
	s.send(map[string]any{"key": command.Key, "end": true})
}
