package daemon

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/daemon/websocket"
)

// A Connection multiplexes its live follows over one GET /events socket.
// One reader goroutine routes each frame by key into that follow's bounded
// queue, and the follow's caller decodes batches from its own goroutine, so a
// slow consumer delays only itself. A follow whose queue fills is ended with
// a transient failure, as the daemon ends a follow it cannot keep up with:
// its caller resumes from the last batch it fully consumed. Losing the socket
// ends every follow the same way. The socket closes when its last follow
// leaves.
const (
	// followQueueBatches and followQueueBytes bound what one follow holds
	// between the reader and its consumer.
	followQueueBatches = 64
	followQueueBytes   = 4 << 20
	// socketReadWait is three missed 15 second daemon keepalives.
	socketReadWait  = 45 * time.Second
	handshakeBytes  = 64 << 10
	refusalBodyWait = 500 * time.Millisecond
)

var errFollowBehind = errors.New("event follow fell behind its daemon; resuming from the last consumed batch")

// Failure codes that a later follow may get past: the daemon refuses them
// with HTTP 429 or 503, which a later attempt can clear.
var transientFollowFailures = map[string]bool{
	"follow_limit":              true,
	"request_unavailable":       true,
	"snapshot_too_large":        true,
	"active_output_unavailable": true,
	"content_unavailable":       true,
	"storage_failed":            true,
	"daemon_unavailable":        true,
	"daemon_stopping":           true,
}

type eventSocketDialer func(context.Context, *Connection) (*websocket.Conn, error)

type eventHub struct {
	dial     eventSocketDialer // nil dials the daemon; tests replace it
	socket   *eventSocket
	openGate chan struct{}
	openOnce sync.Once
	keys     uint64
}

type eventSocket struct {
	ws      *websocket.Conn
	follows map[string]*eventFollow
	mu      sync.Mutex
	closed  bool
}

type eventFollow struct {
	err    error
	queue  chan []byte
	done   chan struct{}
	key    string
	queued atomic.Int64
}

// followCommand is a subscribe command without its key.
type followCommand struct {
	AfterGeneration *string `json:"after_generation,omitempty"`
	AfterSeq        *int64  `json:"after_seq,omitempty"`
	Tail            *int64  `json:"tail,omitempty"`
	Type            string  `json:"type"`
	SessionID       string  `json:"session_id,omitempty"`
	Scope           string  `json:"scope,omitempty"`
}

type eventCommand struct {
	followCommand

	Key string `json:"key"`
}

// followEvents subscribes command and passes each batch to consume until the
// daemon ends the follow (nil), consume fails, ctx ends, or the follow fails.
// accepted runs once, when the first batch arrives and before it is consumed.
func followEvents(ctx context.Context, conn *Connection, command followCommand, accepted func(), consume func([]byte) error) error {
	if conn == nil {
		return errors.New("not connected to Albedo")
	}
	follow, socket, err := conn.events.open(ctx, conn, command)
	if err != nil {
		return err
	}
	defer socket.release(follow)
	for {
		batch, err := follow.next(ctx)
		if batch == nil {
			return err
		}
		if accepted != nil {
			accepted()
			accepted = nil
		}
		err = consume(batch)
		follow.queued.Add(-int64(len(batch)))
		if err != nil {
			return err
		}
	}
}

// next returns the next queued batch, or nil with the follow's outcome once
// every batch queued before it ended has been returned.
func (f *eventFollow) next(ctx context.Context) ([]byte, error) {
	select {
	case batch := <-f.queue:
		return batch, nil
	default:
	}
	select {
	case batch := <-f.queue:
		return batch, nil
	case <-f.done:
		select {
		case batch := <-f.queue:
			return batch, nil
		default:
			return nil, f.err
		}
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (h *eventHub) open(ctx context.Context, conn *Connection, command followCommand) (*eventFollow, *eventSocket, error) {
	h.openOnce.Do(func() { h.openGate = make(chan struct{}, 1) })
	select {
	case h.openGate <- struct{}{}:
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	}
	defer func() { <-h.openGate }()
	for range 2 {
		if err := ctx.Err(); err != nil {
			return nil, nil, err
		}
		socket, err := h.socketForFollow(ctx, conn)
		if err != nil {
			return nil, nil, err
		}
		h.keys++
		follow := &eventFollow{key: strconv.FormatUint(h.keys, 10), queue: make(chan []byte, followQueueBatches), done: make(chan struct{})}
		encoded, err := json.Marshal(eventCommand{followCommand: command, Key: follow.key})
		if ctxErr := ctx.Err(); ctxErr != nil {
			if h.socket == nil {
				_ = socket.ws.NetConn().Close()
			}
			return nil, nil, ctxErr
		}
		if !socket.add(follow) {
			// The socket closed between its last follow leaving and this one.
			h.socket = nil
			continue
		}
		if h.socket == nil {
			h.socket = socket
			go socket.read(h)
		}
		if err == nil {
			err = socket.ws.WriteText(encoded)
		}
		if err != nil {
			failure := streamFailure(StreamTransient, err)
			socket.fail(failure)
			return nil, nil, failure
		}
		return follow, socket, nil
	}
	return nil, nil, streamFailure(StreamTransient, errors.New("event socket closed while subscribing"))
}

// socketForFollow runs under openGate. A newly dialed socket is published only
// once open registers a follow on it.
func (h *eventHub) socketForFollow(ctx context.Context, conn *Connection) (*eventSocket, error) {
	if h.socket != nil {
		return h.socket, nil
	}
	dial := h.dial
	if dial == nil {
		dial = dialEventSocket
	}
	ws, err := dial(ctx, conn)
	if err != nil {
		return nil, classifyStreamFailure(err)
	}
	return &eventSocket{ws: ws, follows: map[string]*eventFollow{}}, nil
}

func (h *eventHub) forget(socket *eventSocket) {
	h.openGate <- struct{}{}
	if h.socket == socket {
		h.socket = nil
	}
	<-h.openGate
}

func (s *eventSocket) add(follow *eventFollow) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return false
	}
	s.follows[follow.key] = follow
	return true
}

// release stops a follow its caller left and closes the socket after the last.
func (s *eventSocket) release(follow *eventFollow) {
	s.mu.Lock()
	_, live := s.follows[follow.key]
	delete(s.follows, follow.key)
	idle := !s.closed && len(s.follows) == 0
	if idle {
		s.closed = true
	}
	s.mu.Unlock()
	switch {
	case idle:
		_ = s.ws.Close()
	case live:
		s.stop(follow.key)
	}
}

func (s *eventSocket) stop(key string) {
	encoded, err := json.Marshal(map[string]string{"key": key, "type": "stop"})
	if err == nil {
		// The reader goroutine must not wait on a write.
		go func() { _ = s.ws.WriteText(encoded) }()
	}
}

func (s *eventSocket) read(hub *eventHub) {
	defer hub.forget(s)
	for {
		_ = s.ws.NetConn().SetReadDeadline(time.Now().Add(socketReadWait))
		message, err := s.ws.ReadMessage()
		if err == nil {
			err = s.route(message)
		}
		if err != nil {
			s.fail(socketFailure(err))
			return
		}
	}
}

func socketFailure(err error) error {
	if _, ok := errors.AsType[*StreamError](err); ok {
		return err
	}
	if errors.Is(err, websocket.ErrProtocol) {
		return streamFailure(StreamProtocol, err)
	}
	return streamFailure(StreamTransient, fmt.Errorf("event socket lost: %w", err))
}

// fail ends every follow with err and closes the socket.
func (s *eventSocket) fail(err error) {
	s.mu.Lock()
	follows := s.follows
	s.follows = map[string]*eventFollow{}
	s.closed = true
	s.mu.Unlock()
	for _, follow := range follows {
		follow.finish(err)
	}
	_ = s.ws.NetConn().Close()
}

func (f *eventFollow) finish(err error) {
	f.err = err
	close(f.done)
}

type eventFrame struct {
	Failure *struct {
		Code   string `json:"code"`
		Detail string `json:"detail"`
	} `json:"failure"`
	Key   *string         `json:"key"`
	Type  string          `json:"type"`
	Batch json.RawMessage `json:"batch"`
	End   bool            `json:"end"`
}

// route delivers one daemon frame. Frames for a key with no follow belong to
// one this client already left and are dropped.
func (s *eventSocket) route(message []byte) error {
	var frame eventFrame
	if err := json.Unmarshal(message, &frame); err != nil {
		return streamFailure(StreamProtocol, fmt.Errorf("event frame: %w", err))
	}
	if frame.Key == nil {
		if frame.Type != "pong" {
			return streamFailure(StreamProtocol, fieldError("event frame key"))
		}
		return nil
	}
	parts := 0
	for _, present := range []bool{frame.Batch != nil, frame.End, frame.Failure != nil} {
		if present {
			parts++
		}
	}
	if parts != 1 || frame.Failure != nil && frame.Failure.Code == "" {
		return streamFailure(StreamProtocol, fieldError("event frame"))
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	follow, ok := s.follows[*frame.Key]
	if !ok {
		if *frame.Key == "" {
			return streamFailure(StreamProtocol, fmt.Errorf("daemon refused an event command: %s", frame.Failure.Detail))
		}
		return nil
	}
	switch {
	case frame.Batch != nil:
		if follow.offer(frame.Batch) {
			return nil
		}
		delete(s.follows, follow.key)
		follow.finish(streamFailure(StreamTransient, errFollowBehind))
		s.stop(follow.key)
	case frame.End:
		delete(s.follows, follow.key)
		follow.finish(nil)
	default:
		delete(s.follows, follow.key)
		follow.finish(followFailure(frame.Failure.Code, frame.Failure.Detail))
	}
	return nil
}

// offer queues batch unless the follow already holds its bound.
func (f *eventFollow) offer(batch []byte) bool {
	size := int64(len(batch))
	if f.queued.Load()+size > followQueueBytes {
		return false
	}
	select {
	case f.queue <- batch:
		f.queued.Add(size)
		return true
	default:
		return false
	}
}

func followFailure(code, detail string) error {
	failure := &APIError{Code: code, Message: detail}
	if transientFollowFailures[code] {
		return streamFailure(StreamTransient, failure)
	}
	return streamFailure(StreamTerminal, failure)
}

// dialEventSocket opens GET /events with the connection's credentials,
// rediscovering the daemon once as a read would.
func dialEventSocket(ctx context.Context, conn *Connection) (*websocket.Conn, error) {
	op := operation{Name: "watch events", Method: http.MethodGet, Policy: readRecovery}
	for attempt := range 2 {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		snapshot, err := conn.operationEndpoint(op)
		if err != nil {
			return nil, err
		}
		ws, err := handshakeEventSocket(ctx, snapshot)
		if err == nil {
			return ws, nil
		}
		recovered, retryErr := retryOrJoinCanceled(ctx, conn, op, snapshot, err, attempt)
		if !recovered {
			return nil, retryErr
		}
	}
	panic("unreachable retry budget")
}

func handshakeEventSocket(ctx context.Context, snapshot ConnectionSnapshot) (*websocket.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	address := net.JoinHostPort("127.0.0.1", strconv.Itoa(snapshot.Port))
	raw, err := (&net.Dialer{}).DialContext(ctx, "tcp", address)
	if err != nil {
		return nil, err
	}
	deadline, _ := ctx.Deadline()
	_ = raw.SetDeadline(deadline)
	stopWatch := context.AfterFunc(ctx, func() { _ = raw.SetDeadline(time.Unix(1, 0)) })
	ws, err := upgradeEventSocket(raw, snapshot)
	if !stopWatch() || err != nil {
		_ = raw.Close()
		if ctx.Err() != nil {
			return nil, errors.Join(err, ctx.Err())
		}
		return nil, err
	}
	_ = raw.SetDeadline(time.Time{})
	return ws, nil
}

func upgradeEventSocket(raw net.Conn, snapshot ConnectionSnapshot) (*websocket.Conn, error) {
	key, err := websocket.NewKey()
	if err != nil {
		return nil, err
	}
	req, err := protocol.NewGetEventsRequest(fmt.Sprintf("http://127.0.0.1:%d/", snapshot.Port))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Upgrade", "websocket")
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Sec-WebSocket-Key", key)
	req.Header.Set("Sec-WebSocket-Version", "13")
	if snapshot.Token != "" {
		req.Header.Set("Authorization", "Bearer "+snapshot.Token)
	}
	if failure := req.Write(raw); failure != nil {
		return nil, failure
	}
	reader := bufio.NewReader(raw)
	res, err := http.ReadResponse(reader, req)
	if err != nil {
		return nil, err
	}
	if res.StatusCode != http.StatusSwitchingProtocols {
		defer func() { _ = res.Body.Close() }()
		// The status alone classifies a refusal whose body never finishes.
		_ = raw.SetReadDeadline(time.Now().Add(refusalBodyWait))
		return nil, handshakeRefusal(res)
	}
	if !strings.EqualFold(res.Header.Get("Upgrade"), "websocket") || !headerHasToken(res.Header, "Connection", "upgrade") || res.Header.Get("Sec-WebSocket-Accept") != websocket.AcceptKey(key) {
		return nil, streamFailure(StreamProtocol, errors.New("daemon answered GET /events with an invalid WebSocket handshake"))
	}
	return websocket.NewConn(raw, reader, true), nil
}

func handshakeRefusal(res *http.Response) error {
	failure := &APIError{StatusCode: res.StatusCode}
	if body, err := readBounded(res.Body, handshakeBytes); err == nil {
		if decoded, ok := errors.AsType[*APIError](decodeAPIError(res.StatusCode, body)); ok {
			failure = decoded
		}
	}
	if failure.Code == "" && res.StatusCode == http.StatusUnauthorized && strings.HasPrefix(res.Header.Get("WWW-Authenticate"), "Bearer") {
		failure.Code = "authentication_required"
	}
	return failure
}

func headerHasToken(header http.Header, name, token string) bool {
	for _, value := range header.Values(name) {
		for part := range strings.SplitSeq(value, ",") {
			if strings.EqualFold(strings.TrimSpace(part), token) {
				return true
			}
		}
	}
	return false
}
