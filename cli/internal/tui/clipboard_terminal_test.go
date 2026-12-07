package tui

import (
	"bytes"
	"encoding/base64"
	"image"
	"image/png"
	"math/rand/v2"
	"testing"

	"albedo/cli/internal/daemon"

	uv "github.com/charmbracelet/ultraviolet"
)

// terminalStyle is how a terminal words an OSC 5522 read reply.
type terminalStyle struct {
	// id names the request's id as kitty and ghostty echo it; foot leaves it out.
	id string
	// chunk is the raw bytes of each DATA packet; the protocol says 4096.
	chunk int
	// okPerMime opens each requested mime type with its own OK and ends the
	// run with an empty section for the second, as foot does.
	okPerMime bool
}

// pasteReply plays a terminal answering an image read with data: the reply
// packets as the terminal writes them.
func pasteReply(style terminalStyle, data []byte) []uv.UnknownOscEvent {
	b64 := base64.StdEncoding.EncodeToString
	packet := func(meta, payload string) uv.UnknownOscEvent {
		if style.id != "" {
			meta += ":id=" + style.id
		}
		return uv.UnknownOscEvent("\x1b]5522;" + meta + ";" + payload + "\x1b\\")
	}
	mime := func(name string) string { return "type=read:status=DATA:mime=" + b64([]byte(name)) }
	events := []uv.UnknownOscEvent{packet("type=read:status=OK", "")}
	for len(data) > 0 {
		n := min(len(data), style.chunk)
		events = append(events, packet(mime("image/png"), b64(data[:n])))
		data = data[n:]
	}
	if style.okPerMime {
		events = append(events, packet("type=read:status=OK", ""), packet(mime("image/jpeg"), ""))
	}
	return append(events, packet("type=read:status=DONE", ""))
}

func TestTerminalClipboardReadAnswers(t *testing.T) {
	// noise keeps the PNG past one 4096-byte chunk
	noise := image.NewRGBA(image.Rect(0, 0, 64, 64))
	//nolint:gosec // G404: deterministic non-cryptographic noise for PNG test fixture.
	rng := rand.New(rand.NewPCG(1, 2))
	for i := range noise.Pix {
		noise.Pix[i] = byte(rng.Uint32() & 0xff)
	}
	var pngBytes bytes.Buffer
	if err := png.Encode(&pngBytes, noise); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		style   func(pending string) terminalStyle
		name    string
		wantImg bool
	}{
		{name: "echoed id", style: func(pending string) terminalStyle { return terminalStyle{id: pending, chunk: 4096} }, wantImg: true},
		{name: "foot", style: func(string) terminalStyle { return terminalStyle{chunk: 4099, okPerMime: true} }, wantImg: true},
		{name: "another client's id", style: func(string) terminalStyle { return terminalStyle{id: "someone-else", chunk: 4096} }, wantImg: false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := newTestChatModel(t, &daemon.Session{ID: "s"})
			m.terminalClipboard = terminalClipboardRead{}
			m.readTerminalClipboard()
			var done *ClipboardImagePastedMsg
			for _, event := range pasteReply(tc.style(m.terminalClipboard.id), pngBytes.Bytes()) {
				cmd, handled := m.handleTerminalClipboard(event)
				if !handled {
					t.Fatalf("%q was not handled", event)
				}
				if cmd != nil {
					msg := cmd().(ClipboardImagePastedMsg)
					done = &msg
				}
			}
			if !tc.wantImg {
				if done != nil || m.terminalClipboard.id == "" {
					t.Fatalf("a reply to another request ended the read: %+v", done)
				}
				return
			}
			if done == nil || done.Err != nil || done.Image == nil {
				t.Fatalf("read did not yield an image: %+v", done)
			}
		})
	}
}
