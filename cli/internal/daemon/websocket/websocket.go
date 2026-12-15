// Package websocket is the part of RFC 6455 the daemon's event socket
// (GET /events) uses: text messages, fragmentation, ping, pong, and close.
// It has no extensions, subprotocols, or binary messages.
package websocket

import (
	"bufio"
	"crypto/rand"
	"crypto/sha1" //nolint:gosec // G505: RFC 6455 defines the accept key with SHA-1
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"
	"unicode/utf8"
)

// WriteWait bounds how long one frame write may wait for the peer.
const WriteWait = 10 * time.Second

// MessageLimit is the largest message the daemon sends on GET /events.
const MessageLimit = 1 << 20

// Opcodes this package reads and writes.
const (
	OpContinuation byte = 0x0
	OpText         byte = 0x1
	OpBinary       byte = 0x2
	OpClose        byte = 0x8
	OpPing         byte = 0x9
	OpPong         byte = 0xA
)

const acceptGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

// ErrProtocol marks a peer that broke RFC 6455 or this package's limits.
var ErrProtocol = errors.New("websocket protocol violation")

// CloseError is the close frame a peer sent.
type CloseError struct {
	Reason string
	Code   int
}

func (e *CloseError) Error() string {
	return fmt.Sprintf("websocket closed by peer (%d %s)", e.Code, e.Reason)
}

func violation(format string, args ...any) error {
	return fmt.Errorf("%w: %s", ErrProtocol, fmt.Sprintf(format, args...))
}

// Frame is one RFC 6455 frame with its payload unmasked.
type Frame struct {
	Payload []byte
	Op      byte
	Fin     bool
}

func control(op byte) bool { return op&0x8 != 0 }

// NewKey returns a random Sec-WebSocket-Key.
func NewKey() (string, error) {
	var nonce [16]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(nonce[:]), nil
}

// AcceptKey is the Sec-WebSocket-Accept a server answers for key.
func AcceptKey(key string) string {
	sum := sha1.Sum([]byte(key + acceptGUID)) //nolint:gosec // G401: fixed by RFC 6455
	return base64.StdEncoding.EncodeToString(sum[:])
}

// WriteFrame encodes frame. A client passes a mask key; a server passes nil.
func WriteFrame(w io.Writer, frame Frame, mask *[4]byte) error {
	header := make([]byte, 2, 14)
	header[0] = frame.Op & 0x0f
	if frame.Fin {
		header[0] |= 0x80
	}
	length := len(frame.Payload)
	switch {
	case length <= 125:
		header[1] = byte(length)
	case length <= 0xffff:
		header[1] = 126
		header = binary.BigEndian.AppendUint16(header, uint16(length))
	default:
		header[1] = 127
		header = binary.BigEndian.AppendUint64(header, uint64(length))
	}
	payload := frame.Payload
	if mask != nil {
		header[1] |= 0x80
		header = append(header, mask[:]...)
		payload = make([]byte, length)
		for i, b := range frame.Payload {
			payload[i] = b ^ mask[i%4]
		}
	}
	_, err := w.Write(append(header, payload...))
	return err
}

// ReadFrame decodes one frame of at most limit payload bytes. masked says
// whether the peer must mask: a client reads unmasked server frames.
func ReadFrame(r io.Reader, limit uint64, masked bool) (Frame, error) {
	var head [2]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		return Frame{}, err
	}
	frame := Frame{Fin: head[0]&0x80 != 0, Op: head[0] & 0x0f}
	if head[0]&0x70 != 0 {
		return Frame{}, violation("reserved bits set without an extension")
	}
	switch frame.Op {
	case OpContinuation, OpText, OpBinary, OpClose, OpPing, OpPong:
	default:
		return Frame{}, violation("unknown opcode %#x", frame.Op)
	}
	if (head[1]&0x80 != 0) != masked {
		return Frame{}, violation("frame masking does not match the peer's role")
	}
	length, err := readLength(r, head[1]&0x7f)
	if err != nil {
		return Frame{}, err
	}
	if control(frame.Op) && (!frame.Fin || length > 125) {
		return Frame{}, violation("control frame is fragmented or longer than 125 bytes")
	}
	if length > limit {
		return Frame{}, violation("frame of %d bytes exceeds the %d byte limit", length, limit)
	}
	var key [4]byte
	if masked {
		if _, err := io.ReadFull(r, key[:]); err != nil {
			return Frame{}, unexpected(err)
		}
	}
	frame.Payload = make([]byte, length)
	if _, err := io.ReadFull(r, frame.Payload); err != nil {
		return Frame{}, unexpected(err)
	}
	if masked {
		for i := range frame.Payload {
			frame.Payload[i] ^= key[i%4]
		}
	}
	return frame, nil
}

// readLength decodes the payload length, which must use its shortest form.
func readLength(r io.Reader, short byte) (uint64, error) {
	switch short {
	case 126:
		var extended [2]byte
		if _, err := io.ReadFull(r, extended[:]); err != nil {
			return 0, unexpected(err)
		}
		length := uint64(binary.BigEndian.Uint16(extended[:]))
		if length <= 125 {
			return 0, violation("payload length is not minimally encoded")
		}
		return length, nil
	case 127:
		var extended [8]byte
		if _, err := io.ReadFull(r, extended[:]); err != nil {
			return 0, unexpected(err)
		}
		length := binary.BigEndian.Uint64(extended[:])
		if length <= 0xffff || length>>63 != 0 {
			return 0, violation("payload length is not minimally encoded")
		}
		return length, nil
	default:
		return uint64(short), nil
	}
}

// unexpected reports a frame cut off after its first byte.
func unexpected(err error) error {
	if errors.Is(err, io.EOF) {
		return io.ErrUnexpectedEOF
	}
	return err
}

// Conn is one open socket. One goroutine reads; any goroutine may write.
type Conn struct {
	net    net.Conn
	reader *bufio.Reader
	write  sync.Mutex
	client bool
}

// NewConn wraps a socket whose handshake has finished. reader holds any bytes
// buffered past the handshake. client says this end masks what it writes.
func NewConn(conn net.Conn, reader *bufio.Reader, client bool) *Conn {
	return &Conn{net: conn, reader: reader, client: client}
}

// NetConn is the underlying socket, for deadlines.
func (c *Conn) NetConn() net.Conn { return c.net }

// ReadMessage returns the next complete text message. It answers pings,
// skips pongs, joins fragments, and on a close frame answers it and returns
// a *CloseError.
func (c *Conn) ReadMessage() ([]byte, error) {
	var message []byte
	started := false
	for {
		frame, err := ReadFrame(c.reader, MessageLimit, !c.client)
		if err != nil {
			return nil, err
		}
		if control(frame.Op) {
			if err = c.answerControl(frame); err != nil {
				return nil, err
			}
			continue
		}
		if message, err = join(message, started, frame); err != nil {
			return nil, err
		}
		started = true
		if frame.Fin {
			if !utf8.Valid(message) {
				return nil, violation("text message is not UTF-8")
			}
			return message, nil
		}
	}
}

// join adds a data frame to the message read so far; started says whether a
// text frame has begun it.
func join(message []byte, started bool, frame Frame) ([]byte, error) {
	switch {
	case frame.Op == OpBinary:
		return nil, violation("binary message on a text socket")
	case frame.Op == OpText && started:
		return nil, violation("new message before the previous one finished")
	case frame.Op == OpText:
		return frame.Payload, nil
	case !started:
		return nil, violation("continuation without a message")
	case len(message)+len(frame.Payload) > MessageLimit:
		return nil, violation("message exceeds the %d byte limit", MessageLimit)
	default:
		return append(message, frame.Payload...), nil
	}
}

// answerControl answers a ping with a pong and a close with a close, which
// it then reports as a *CloseError. A pong needs no answer.
func (c *Conn) answerControl(frame Frame) error {
	switch frame.Op {
	case OpPing:
		return c.writeFrame(Frame{Fin: true, Op: OpPong, Payload: frame.Payload})
	case OpClose:
		return c.answerClose(frame.Payload)
	default:
		return nil
	}
}

func (c *Conn) answerClose(payload []byte) error {
	closed := &CloseError{Code: 1005}
	if len(payload) == 1 {
		return violation("close frame with a one-byte payload")
	}
	if len(payload) >= 2 {
		closed.Code = int(binary.BigEndian.Uint16(payload))
		closed.Reason = string(payload[2:])
	}
	echo := payload[:min(len(payload), 2)]
	_ = c.writeFrame(Frame{Fin: true, Op: OpClose, Payload: echo})
	return closed
}

// WriteText sends one unfragmented text message.
func (c *Conn) WriteText(message []byte) error {
	return c.writeFrame(Frame{Fin: true, Op: OpText, Payload: message})
}

func (c *Conn) writeFrame(frame Frame) error {
	var mask *[4]byte
	if c.client {
		mask = new([4]byte)
		if _, err := rand.Read(mask[:]); err != nil {
			return err
		}
	}
	c.write.Lock()
	defer c.write.Unlock()
	// A peer that stops reading must not hold a writer forever.
	_ = c.net.SetWriteDeadline(time.Now().Add(WriteWait))
	return WriteFrame(c.net, frame, mask)
}

// Close sends a normal close frame and closes the socket without waiting
// for the peer's answer.
func (c *Conn) Close() error {
	c.write.Lock()
	_ = c.net.SetWriteDeadline(time.Now().Add(time.Second))
	var mask *[4]byte
	if c.client {
		mask = &[4]byte{}
		_, _ = rand.Read(mask[:])
	}
	_ = WriteFrame(c.net, Frame{Fin: true, Op: OpClose, Payload: []byte{0x03, 0xe8}}, mask)
	c.write.Unlock()
	return c.net.Close()
}
