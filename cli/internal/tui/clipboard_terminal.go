package tui

import (
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
)

// kittyClipboardMode is the DEC private mode a terminal reports (DECRQM) when it
// implements the kitty clipboard protocol and its paste events.
const kittyClipboardMode ansi.DECMode = 5522

// The protocol chunks a read at 4096 bytes before base64. foot's patch
// overshoots that by a few bytes, so the limits leave room.
const (
	maxClipboardChunk  = 16 << 10
	maxClipboardPacket = 1024 + (maxClipboardChunk+2)/3*4
)

// A local terminal answers the probe within milliseconds. Terminals that never
// answer fall back to the environment, so waiting longer buys nothing.
const clipboardProbeTimeout = 500 * time.Millisecond

// terminalClipboardRead is the one pending paste: first the capability probe,
// then the read. OSC 5522 replies travel through Bubble Tea's reader, never a
// second TTY reader.
// https://sw.kovidgoyal.net/kitty/clipboard/
type terminalClipboardRead struct {
	id       string
	probing  bool
	mime     string
	data     []byte
	received int
	started  bool
}

type terminalClipboardProbeTimeoutMsg struct {
	SessionID  string
	ID         string
	Generation int64
}

// pasteImage asks the terminal whether it can hand over its clipboard, because
// that terminal, not this machine, holds what the user copied: over ssh, mosh,
// or an attach from another device the two differ. A terminal that does not
// answer is trusted to be local unless the environment says otherwise.
func (m *ChatModel) pasteImage() tea.Cmd {
	if m.terminalClipboard.id != "" {
		return nil
	}
	id := newClipboardID()
	m.terminalClipboard = terminalClipboardRead{id: id, probing: true}
	timeout := terminalClipboardProbeTimeoutMsg{m.SessionID, id, m.Generation}
	return tea.Batch(
		terminalRaw(ansi.RequestMode(kittyClipboardMode)),
		tea.Tick(clipboardProbeTimeout, func(time.Time) tea.Msg { return timeout }),
	)
}

func (m *ChatModel) finishClipboardProbe(supported bool) tea.Cmd {
	m.terminalClipboard = terminalClipboardRead{}
	if supported || isRemote() {
		return m.readTerminalClipboard()
	}
	return PasteClipboardImageCmd(m.SessionID, m.Generation)
}

func newClipboardID() string { return fmt.Sprintf("albedo-%d", nextPageGeneration()) }

func terminalRaw(sequence string) tea.Cmd {
	if os.Getenv("TMUX") != "" {
		sequence = ansi.TmuxPassthrough(sequence)
	}
	return tea.Raw(sequence)
}

type terminalClipboardTimeoutMsg struct {
	SessionID  string
	ID         string
	Generation int64
}

func (m *ChatModel) readTerminalClipboard() tea.Cmd {
	if m.terminalClipboard.id != "" {
		return nil
	}
	id := newClipboardID()
	m.terminalClipboard = terminalClipboardRead{id: id}
	request := "\x1b]5522;type=read:id=" + id + ";" +
		base64.StdEncoding.EncodeToString([]byte("image/png image/jpeg")) + "\x1b\\"
	timeout := terminalClipboardTimeoutMsg{m.SessionID, id, m.Generation}
	return tea.Batch(terminalRaw(request), tea.Tick(30*time.Second, func(time.Time) tea.Msg { return timeout }))
}

func (m *ChatModel) handleTerminalClipboard(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case terminalClipboardProbeTimeoutMsg:
		return m.handleClipboardProbeTimeout(msg), true
	case tea.ModeReportMsg:
		return m.handleClipboardModeReport(msg)
	case terminalClipboardTimeoutMsg:
		return m.handleClipboardReadTimeout(msg), true
	case uv.UnknownOscEvent:
		return m.handleTerminalClipboardOSC(msg)
	}
	return nil, false
}

func (m *ChatModel) handleClipboardProbeTimeout(msg terminalClipboardProbeTimeoutMsg) tea.Cmd {
	if msg.SessionID != m.SessionID || msg.Generation != m.Generation || msg.ID != m.terminalClipboard.id || !m.terminalClipboard.probing {
		return nil
	}
	return m.finishClipboardProbe(false)
}

func (m *ChatModel) handleClipboardModeReport(msg tea.ModeReportMsg) (tea.Cmd, bool) {
	if msg.Mode != kittyClipboardMode {
		return nil, false
	}
	if !m.terminalClipboard.probing {
		return nil, true
	}
	switch msg.Value {
	case ansi.ModeSet, ansi.ModeReset, ansi.ModePermanentlySet:
		return m.finishClipboardProbe(true), true
	case ansi.ModeNotRecognized, ansi.ModePermanentlyReset:
		return m.finishClipboardProbe(false), true
	}
	return m.finishClipboardProbe(false), true
}

func (m *ChatModel) handleClipboardReadTimeout(msg terminalClipboardTimeoutMsg) tea.Cmd {
	if msg.SessionID != m.SessionID || msg.Generation != m.Generation || msg.ID != m.terminalClipboard.id {
		return nil
	}
	err := errors.New("image paste timed out; use a terminal with OSC 5522 support (such as kitty) " +
		"and allow clipboard reads; in tmux, set -g allow-passthrough on")
	return m.finishTerminalClipboard(err)
}

func (m *ChatModel) handleTerminalClipboardOSC(msg uv.UnknownOscEvent) (tea.Cmd, bool) {
	packet, ok := strings.CutPrefix(string(msg), "\x1b]5522;")
	if !ok {
		return nil, false
	}
	packet = strings.TrimSuffix(strings.TrimSuffix(packet, "\x1b\\"), "\a")
	metadata, payload, _ := strings.Cut(packet, ";")
	if len(metadata) > 1024 {
		return nil, true
	}
	fields := map[string]string{}
	for field := range strings.SplitSeq(metadata, ":") {
		key, value, ok := strings.Cut(field, "=")
		if ok {
			fields[key] = value
		}
	}
	// foot's replies leave the id out; only one read is ever pending, so
	// a reply without one is its answer
	r := &m.terminalClipboard
	if r.id == "" || r.probing || fields["type"] != "read" || (fields["id"] != "" && fields["id"] != r.id) {
		return nil, true
	}
	if len(packet) > maxClipboardPacket {
		return m.finishTerminalClipboard(errors.New("oversized terminal clipboard response")), true
	}
	done, err := r.accept(fields, payload)
	if done {
		return m.finishTerminalClipboard(err), true
	}
	return nil, true
}

func (r *terminalClipboardRead) accept(fields map[string]string, payload string) (bool, error) {
	switch fields["status"] {
	case "OK":
		// foot answers each requested mime type with an OK of its own
		r.started = true
		return false, nil
	case "DATA":
		return r.acceptData(fields["mime"], payload)
	case "DONE":
		if !r.started {
			return true, errors.New("clipboard response ended before its acknowledgement")
		}
		return true, nil
	case "EPERM":
		return true, errors.New("clipboard access denied; allow the clipboard read in your terminal and try again")
	case "ENOSYS":
		return true, errors.New("the terminal does not support image clipboard reads")
	case "EBUSY":
		return true, errors.New("the terminal clipboard is busy; try again")
	default:
		return true, errors.New("invalid terminal clipboard response")
	}
}

func (r *terminalClipboardRead) acceptData(encodedMime, payload string) (bool, error) {
	if !r.started {
		return true, errors.New("clipboard data arrived before its acknowledgement")
	}
	mime, err := decodeClipboardChunk(encodedMime, 64)
	if err != nil || (string(mime) != "image/png" && string(mime) != "image/jpeg") {
		return true, errors.New("unexpected clipboard image type")
	}
	data, err := decodeClipboardChunk(payload, maxClipboardChunk)
	if err != nil {
		return true, err
	}
	if r.received+len(data) > MaxClipBytes {
		return true, fmt.Errorf("clipboard image exceeds the %d MiB a paste may hold", MaxClipBytes>>20)
	}
	r.received += len(data)
	if r.mime == "" {
		r.mime = string(mime)
	}
	if r.mime == string(mime) {
		r.data = append(r.data, data...)
	}
	return false, nil
}

func decodeClipboardChunk(encoded string, limit int) ([]byte, error) {
	if len(encoded) > base64.StdEncoding.EncodedLen(limit) || strings.ContainsAny(encoded, "\r\n") {
		return nil, errors.New("invalid or oversized clipboard chunk")
	}
	data, err := base64.StdEncoding.Strict().DecodeString(encoded)
	if err != nil || len(data) > limit {
		return nil, errors.New("invalid or oversized clipboard chunk")
	}
	return data, nil
}

func (m *ChatModel) finishTerminalClipboard(err error) tea.Cmd {
	data := m.terminalClipboard.data
	m.terminalClipboard = terminalClipboardRead{}
	sessionID, gen := m.SessionID, m.Generation
	return func() tea.Msg {
		if err != nil {
			return clipboardImagePasted(sessionID, gen, nil, err)
		}
		if len(data) == 0 {
			// a file copied on this machine never reaches the terminal. read it from disk
			if pasted, ok := pasteClipboardFile(sessionID, gen); ok {
				return pasted
			}
			return clipboardImagePasted(sessionID, gen, nil, errors.New("the local clipboard has no PNG or JPEG image"))
		}
		img, err := clipboardImage(data)
		return clipboardImagePasted(sessionID, gen, img, err)
	}
}
