package websocket

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"testing"
	"time"

	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

func drawFrame(r *rapid.T) Frame {
	op := rapid.SampledFrom([]byte{OpContinuation, OpText, OpBinary, OpClose, OpPing, OpPong}).Draw(r, "op")
	// Lengths cluster around the 125, 126, and 65535 encoding boundaries.
	length := rapid.OneOf(rapid.IntRange(0, 130), rapid.IntRange(65530, 65540), rapid.IntRange(0, 70000)).Draw(r, "length")
	if control(op) {
		length = min(length, 125)
	}
	return Frame{Fin: control(op) || rapid.Bool().Draw(r, "fin"), Op: op, Payload: rapid.SliceOfN(rapid.Byte(), length, length).Draw(r, "payload")}
}

// Every frame either role writes decodes to itself for the other role, at
// every payload length encoding.
func TestFrameRoundTrip(t *testing.T) {
	property.Check(t, func(r *rapid.T) {
		frame := drawFrame(r)
		masked := rapid.Bool().Draw(r, "masked")
		var mask *[4]byte
		if masked {
			mask = &[4]byte{}
			copy(mask[:], rapid.SliceOfN(rapid.Byte(), 4, 4).Draw(r, "mask"))
		}
		var wire bytes.Buffer
		if err := WriteFrame(&wire, frame, mask); err != nil {
			r.Fatal(err)
		}
		decoded, err := ReadFrame(&wire, MessageLimit, masked)
		if err != nil {
			r.Fatalf("decode: %v", err)
		}
		if decoded.Fin != frame.Fin || decoded.Op != frame.Op || !bytes.Equal(decoded.Payload, frame.Payload) || wire.Len() != 0 {
			r.Fatalf("decoded %+v from %+v", decoded, frame)
		}
	})
}

// A message split into any fragments, with pings and pongs between them and
// cut into any network chunks, reads back whole, and each ping is answered
// with a pong carrying its payload, in order.
func TestReadMessageJoinsFragmentsAndAnswersPings(t *testing.T) {
	property.Check(t, func(r *rapid.T) {
		message := []byte(rapid.StringN(0, 300, -1).Draw(r, "message"))
		var wire bytes.Buffer
		var pings [][]byte
		rest := message
		first := true
		for {
			if rapid.Bool().Draw(r, "control between") {
				payload := []byte(rapid.StringN(0, 20, 125).Draw(r, "control payload"))
				op := rapid.SampledFrom([]byte{OpPing, OpPong}).Draw(r, "control op")
				if op == OpPing {
					pings = append(pings, payload)
				}
				_ = WriteFrame(&wire, Frame{Fin: true, Op: op, Payload: payload}, nil)
			}
			size := rapid.IntRange(0, len(rest)).Draw(r, "fragment")
			fin := size == len(rest) && rapid.Bool().Draw(r, "end here")
			op := OpContinuation
			if first {
				op = OpText
			}
			_ = WriteFrame(&wire, Frame{Fin: fin, Op: op, Payload: rest[:size]}, nil)
			rest, first = rest[size:], false
			if fin {
				break
			}
		}
		chunk := rapid.IntRange(1, 64).Draw(r, "chunk")
		peer := &recordingConn{reader: &chunkReader{data: wire.Bytes(), chunk: chunk}}
		conn := NewConn(peer, bufio.NewReader(peer), true)
		got, err := conn.ReadMessage()
		if err != nil || !bytes.Equal(got, message) {
			r.Fatalf("read %q, %v; want %q", got, err, message)
		}
		var answers [][]byte
		written := bytes.NewReader(peer.written.Bytes())
		for written.Len() > 0 {
			frame, err := ReadFrame(written, MessageLimit, true)
			if err != nil || frame.Op != OpPong {
				r.Fatalf("client wrote %+v, %v; want only pongs", frame, err)
			}
			answers = append(answers, frame.Payload)
		}
		if len(answers) != len(pings) {
			r.Fatalf("answered %d pings, sent %d", len(answers), len(pings))
		}
		for i := range pings {
			if !bytes.Equal(answers[i], pings[i]) {
				r.Fatalf("pong %d carries %q, ping had %q", i, answers[i], pings[i])
			}
		}
	})
}

func TestReadMessageRefusesMalformedFrames(t *testing.T) {
	long := func(length uint64) []byte {
		return binary.BigEndian.AppendUint64([]byte{0x81, 127}, length)
	}
	for name, wire := range map[string][]byte{
		"masked server frame":     {0x81, 0x80, 1, 2, 3, 4},
		"reserved bit":            {0xc1, 0x00},
		"unknown opcode":          {0x83, 0x00},
		"fragmented ping":         {0x09, 0x00},
		"long ping":               append([]byte{0x89, 126, 0, 126}, make([]byte, 126)...),
		"padded short length":     append([]byte{0x81, 126, 0, 5}, "hello"...),
		"padded medium length":    long(5),
		"length sign bit":         long(1 << 63),
		"oversized frame":         long(MessageLimit + 1),
		"binary message":          {0x82, 0x00},
		"orphan continuation":     {0x80, 0x00},
		"text inside a message":   {0x01, 0x01, 'a', 0x81, 0x01, 'b'},
		"invalid UTF-8":           {0x81, 0x02, 0xc3, 0x28},
		"split invalid UTF-8":     {0x01, 0x01, 0xc3, 0x80, 0x01, 0x28},
		"one byte close payload":  {0x88, 0x01, 0x03},
		"oversized joined length": oversizedFragments(),
	} {
		t.Run(name, func(t *testing.T) {
			peer := &recordingConn{reader: bytes.NewReader(wire)}
			_, err := NewConn(peer, bufio.NewReader(peer), true).ReadMessage()
			if !errors.Is(err, ErrProtocol) {
				t.Fatalf("got %v, want a protocol violation", err)
			}
		})
	}
}

func oversizedFragments() []byte {
	var wire bytes.Buffer
	half := make([]byte, MessageLimit/2+1)
	_ = WriteFrame(&wire, Frame{Op: OpText, Payload: half}, nil)
	_ = WriteFrame(&wire, Frame{Fin: true, Op: OpContinuation, Payload: half}, nil)
	return wire.Bytes()
}

func TestReadMessageReportsCloseAndTruncation(t *testing.T) {
	peer := &recordingConn{reader: bytes.NewReader([]byte{0x88, 0x04, 0x03, 0xe9, 'b', 'y'})}
	_, err := NewConn(peer, bufio.NewReader(peer), true).ReadMessage()
	closed, ok := errors.AsType[*CloseError](err)
	if !ok || closed.Code != 1001 || closed.Reason != "by" {
		t.Fatalf("close frame read as %v", err)
	}
	answer, err := ReadFrame(bytes.NewReader(peer.written.Bytes()), MessageLimit, true)
	if err != nil || answer.Op != OpClose || !bytes.Equal(answer.Payload, []byte{0x03, 0xe9}) {
		t.Fatalf("close answered with %+v, %v", answer, err)
	}
	peer = &recordingConn{reader: bytes.NewReader([]byte{0x81, 0x05, 'h', 'e'})}
	if _, err := NewConn(peer, bufio.NewReader(peer), true).ReadMessage(); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("truncated frame read as %v", err)
	}
}

type chunkReader struct {
	data  []byte
	chunk int
}

func (c *chunkReader) Read(p []byte) (int, error) {
	if len(c.data) == 0 {
		return 0, io.EOF
	}
	n := copy(p[:min(len(p), c.chunk)], c.data)
	c.data = c.data[n:]
	return n, nil
}

// recordingConn reads scripted bytes and records what the client writes.
type recordingConn struct {
	net.Conn

	reader  io.Reader
	written bytes.Buffer
}

func (c *recordingConn) Read(p []byte) (int, error)  { return c.reader.Read(p) }
func (c *recordingConn) Write(p []byte) (int, error) { return c.written.Write(p) }
func (c *recordingConn) SetWriteDeadline(time.Time) error {
	return nil
}
