package tui

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"strings"
	"testing"
	"unicode"
	"unicode/utf8"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
)

// FuzzTerminalClipboardOSC fuzzes OSC 5522 terminal clipboard response parsing,
// DECRQM mode reports, and base64 chunk decoding across arbitrary escape
// sequences, malformed payloads, oversized metadata/packets, and state
// transitions.
func FuzzTerminalClipboardOSC(f *testing.F) {
	pngMIME := base64.StdEncoding.EncodeToString([]byte("image/png"))
	jpegMIME := base64.StdEncoding.EncodeToString([]byte("image/jpeg"))
	txtMIME := base64.StdEncoding.EncodeToString([]byte("text/plain"))
	sampleData := base64.StdEncoding.EncodeToString([]byte("\x89PNG\r\n\x1a\nhello"))

	f.Add(
		"\x1b]5522;type=read:status=OK:id=fuzz-1;\x1b\\",
		"\x1b]5522;type=read:status=DATA:id=fuzz-1:mime="+pngMIME+";"+sampleData+"\x1b\\",
		"\x1b]5522;type=read:status=DONE:id=fuzz-1;\x1b\\",
		true, false, uint8(1),
	)
	f.Add(
		"\x1b]5522;type=read:status=OK;\a",
		"\x1b]5522;type=read:status=DATA:mime="+jpegMIME+";"+sampleData+"\a",
		"\x1b]5522;type=read:status=DONE;\a",
		true, false, uint8(2),
	)
	f.Add(
		"\x1b]5522;type=read:status=DATA:mime="+pngMIME+";"+sampleData+"\x1b\\",
		"\x1b]5522;type=read:status=DONE;\x1b\\",
		"\x1b]5522;type=read:status=EPERM;\x1b\\",
		true, false, uint8(0),
	)
	f.Add(
		"\x1b]5522;type=read:status=OK;\x1b\\",
		"\x1b]5522;type=read:status=DATA:mime="+txtMIME+";"+sampleData+"\x1b\\",
		"\x1b]5522;type=read:status=ENOSYS;\x1b\\",
		true, false, uint8(3),
	)
	f.Add(
		"\x1b]5522;type=read:status=OK:id=other;\x1b\\",
		"\x1b]5522;type=write:status=OK:id=fuzz-1;\x1b\\",
		"\x1b]5522;type=read:status=EBUSY;\x1b\\",
		true, false, uint8(4),
	)
	f.Add(
		"\x1b]52;c;aGVsbG8=\a",
		"\x1b]8;;https://example.com\x1b\\",
		"\x1b[31mnot-osc\x1b[0m",
		true, false, uint8(1),
	)
	f.Add(
		"\x1b]5522;"+strings.Repeat("a=b:", 300)+";\x1b\\",
		"\x1b]5522;type=read:status=OK;\x1b\\",
		"\x1b]5522;type=read:status=DATA:mime="+pngMIME+";AA\nBB\x1b\\",
		true, false, uint8(0),
	)
	f.Add(
		"\x1b]5522;type=read:status=OK;\x1b\\",
		"\x1b]5522;type=read:status=DATA:mime=\xff\xfe;not-base64!!!\x1b\\",
		"\x1b]5522;type=read:status=UNKNOWN;\x1b\\",
		true, true, uint8(2),
	)
	f.Add("", "\x1b_Ga=T;data\x1b\\", "\x1bPq#0\x1b\\", false, false, uint8(5))

	f.Fuzz(func(t *testing.T, pkt1, pkt2, pkt3 string, active, probing bool, modeVal uint8) {
		if len(pkt1)+len(pkt2)+len(pkt3) > 32*1024 {
			return
		}

		// 1. decodeClipboardChunk strictness and length bounds.
		for _, sample := range []string{pkt1, pkt2, pkt3} {
			for _, limit := range []int{0, 1, 64, maxClipboardChunk} {
				data, err := decodeClipboardChunk(sample, limit)
				if err != nil {
					continue
				}
				if len(data) > limit {
					t.Fatalf("decodeClipboardChunk decoded %d bytes exceeding limit %d", len(data), limit)
				}
				if strings.ContainsAny(sample, "\r\n") {
					t.Fatalf("decodeClipboardChunk accepted CR/LF in %q", sample)
				}
				if base64.StdEncoding.EncodeToString(data) != sample {
					t.Fatalf("decodeClipboardChunk accepted non-canonical base64 %q", sample)
				}
			}
		}

		// 2. handleTerminalClipboardOSC state machine invariants.
		m := ChatModel{SessionID: "s", Generation: 1}
		if active {
			m.terminalClipboard = terminalClipboardRead{id: "fuzz-1", probing: probing}
		}
		for _, raw := range []string{pkt1, pkt2, pkt3} {
			before := m.terminalClipboard
			cmd, handled := m.handleTerminalClipboard(uv.UnknownOscEvent(raw))
			is5522 := strings.HasPrefix(raw, "\x1b]5522;")
			if handled != is5522 {
				t.Fatalf("handled=%v want %v for %q", handled, is5522, raw)
			}
			if !is5522 {
				if cmd != nil {
					t.Fatalf("non-5522 OSC returned non-nil cmd for %q", raw)
				}
				if m.terminalClipboard.id != before.id || m.terminalClipboard.started != before.started || m.terminalClipboard.received != before.received {
					t.Fatalf("non-5522 OSC mutated clipboard state")
				}
				continue
			}
			if before.id == "" || before.probing {
				if cmd != nil || m.terminalClipboard.started != before.started || m.terminalClipboard.received != before.received {
					t.Fatalf("OSC 5522 mutated inactive/probing clipboard state: before=%+v after=%+v", before, m.terminalClipboard)
				}
			}
			if cmd != nil {
				if m.terminalClipboard.id != "" || m.terminalClipboard.started || m.terminalClipboard.received != 0 || len(m.terminalClipboard.data) != 0 {
					t.Fatalf("finished clipboard read did not reset state: %+v", m.terminalClipboard)
				}
			}
			if m.terminalClipboard.received < 0 || m.terminalClipboard.received > MaxClipBytes {
				t.Fatalf("received=%d out of [0, %d]", m.terminalClipboard.received, MaxClipBytes)
			}
			if len(m.terminalClipboard.data) > m.terminalClipboard.received {
				t.Fatalf("len(data)=%d exceeds received=%d", len(m.terminalClipboard.data), m.terminalClipboard.received)
			}
		}

		// 3. DECRQM ModeReportMsg handling must ignore unrelated modes and
		// never panic on arbitrary mode values.
		mMode := ChatModel{
			SessionID:         "s",
			Generation:        1,
			terminalClipboard: terminalClipboardRead{id: "fuzz-1", probing: probing},
		}
		cmd, handled := mMode.handleTerminalClipboard(tea.ModeReportMsg{
			Mode:  ansi.DECMode(5521),
			Value: ansi.ModeSetting(modeVal),
		})
		if handled || cmd != nil {
			t.Fatalf("unrelated DECRQM mode 5521 was handled: cmd=%v handled=%v", cmd != nil, handled)
		}
		_, handled = mMode.handleTerminalClipboard(tea.ModeReportMsg{
			Mode:  kittyClipboardMode,
			Value: ansi.ModeSetting(modeVal),
		})
		if !handled {
			t.Fatalf("DECRQM mode %d was not handled", kittyClipboardMode)
		}
	})
}

// FuzzTerminalClipboardChunkedRead verifies chunked-read equivalence for OSC
// 5522 clipboard transfers across arbitrary chunk boundaries, kitty vs foot
// framing, BEL vs ST terminators, second-MIME trailing chunks, and interleaved
// foreign packets.
func FuzzTerminalClipboardChunkedRead(f *testing.F) {
	f.Add([]byte("hello png bytes"), []byte("jpeg alt"), uint16(4), byte(0))
	f.Add([]byte("hello png bytes"), []byte("jpeg alt"), uint16(1), byte(0xff))
	f.Add(bytes.Repeat([]byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a}, 500), []byte{1, 2, 3}, uint16(4096), byte(0x05))
	f.Add(bytes.Repeat([]byte{0xab}, 5000), []byte{}, uint16(4099), byte(0x02))
	f.Add([]byte{}, []byte("ignored"), uint16(16), byte(0x03))

	f.Fuzz(func(t *testing.T, payload, altPayload []byte, rawChunk uint16, flags byte) {
		if len(payload) > 32*1024 || len(altPayload) > 8*1024 {
			return
		}
		chunkSize := int(rawChunk)%maxClipboardChunk + 1
		echoID := flags&1 != 0
		useBEL := flags&2 != 0
		useJPEGFirst := flags&4 != 0
		okPerMime := flags&8 != 0
		interleaveNoise := flags&16 != 0

		firstMIME, secondMIME := "image/png", "image/jpeg"
		if useJPEGFirst {
			firstMIME, secondMIME = "image/jpeg", "image/png"
		}
		term := "\x1b\\"
		if useBEL {
			term = "\a"
		}

		const reqID = "albedo-42"
		b64 := base64.StdEncoding.EncodeToString
		makePacket := func(meta, data string) uv.UnknownOscEvent {
			if echoID {
				meta += ":id=" + reqID
			}
			return uv.UnknownOscEvent("\x1b]5522;" + meta + ";" + data + term)
		}

		var events []uv.UnknownOscEvent
		events = append(events, makePacket("type=read:status=OK", ""))
		if interleaveNoise {
			events = append(events,
				uv.UnknownOscEvent("\x1b]5522;type=read:status=EPERM:id=other-client;"+term),
				uv.UnknownOscEvent("\x1b]5522;type=write:status=EPERM:id="+reqID+";"+term),
				uv.UnknownOscEvent("\x1b]52;c;aGVsbG8="+term),
				uv.UnknownOscEvent("\x1b]5522;"+strings.Repeat("x=y:", 300)+";"+term),
			)
		}
		for rest := payload; len(rest) > 0; {
			n := min(len(rest), chunkSize)
			events = append(events, makePacket("type=read:status=DATA:mime="+b64([]byte(firstMIME)), b64(rest[:n])))
			rest = rest[n:]
		}
		if okPerMime {
			events = append(events, makePacket("type=read:status=OK", ""))
		}
		if len(altPayload) > 0 && len(payload) > 0 {
			for rest := altPayload; len(rest) > 0; {
				n := min(len(rest), chunkSize)
				events = append(events, makePacket("type=read:status=DATA:mime="+b64([]byte(secondMIME)), b64(rest[:n])))
				rest = rest[n:]
			}
		}

		m := ChatModel{
			SessionID:         "s",
			Generation:        1,
			terminalClipboard: terminalClipboardRead{id: reqID},
		}
		for i, ev := range events {
			cmd, handled := m.handleTerminalClipboard(ev)
			wantHandled := strings.HasPrefix(string(ev), "\x1b]5522;")
			if handled != wantHandled {
				t.Fatalf("event %d handled=%v want %v", i, handled, wantHandled)
			}
			if cmd != nil {
				t.Fatalf("event %d unexpectedly finished clipboard read early", i)
			}
		}
		if !bytes.Equal(m.terminalClipboard.data, payload) {
			t.Fatalf("reassembled clipboard bytes mismatch: got len=%d want len=%d", len(m.terminalClipboard.data), len(payload))
		}
		if len(payload) > 0 && m.terminalClipboard.mime != firstMIME {
			t.Fatalf("mime=%q want %q", m.terminalClipboard.mime, firstMIME)
		}
		cmd, handled := m.handleTerminalClipboard(makePacket("type=read:status=DONE", ""))
		if !handled || cmd == nil {
			t.Fatalf("DONE did not finish clipboard read: cmd=%v handled=%v", cmd != nil, handled)
		}
		if m.terminalClipboard.id != "" || len(m.terminalClipboard.data) != 0 {
			t.Fatalf("DONE did not clear clipboard read state: %+v", m.terminalClipboard)
		}
	})
}

// FuzzWindowTitleAndAppleScriptHex fuzzes OSC window title sanitization and
// AppleScript «data ...» hex decoding against untrusted text and escape
// sequences.
func FuzzWindowTitleAndAppleScriptHex(f *testing.F) {
	f.Add("hello world", "sess-1", 120, []byte("«data PNGf89504e47»"))
	f.Add("\x1b]2;injected\x07\x1b[31mred\x1b[0m\x1b_APC\x1b\\\x1bPDCS\x1b\\", "\x1b]0;bad\a", 20, []byte("  «data JPEGffd8ffe0» \n"))
	f.Add("bidi\u202eoverride\u2066zero\u200bwidth\u2028sep\u2029para\x00\x07\x7f\u009b", "id", 10, []byte("«data PNGf»"))
	f.Add("\xff\xfe\x80\xc0\xaf日本語テスト👨‍👩‍👧‍👦", "\xff\xfe", 5, []byte("«data \xff\xfe\x80\x81abcd»"))
	f.Add(strings.Repeat("界", 200), "full-id", 0, []byte("«data PNGf0»"))
	f.Add("   \t\r\n   ", "", -1, []byte("not applescript"))

	f.Fuzz(func(t *testing.T, title, id string, limit int, appleRaw []byte) {
		if len(title) > 4*1024 || len(id) > 1024 || len(appleRaw) > 8*1024 {
			return
		}

		// 1. titleText invariants: valid UTF-8, trimmed, printable-only, bounded.
		got := titleText(title, limit)
		if !utf8.ValidString(got) {
			t.Fatalf("titleText produced invalid UTF-8: %q", got)
		}
		if strings.TrimSpace(got) != got {
			t.Fatalf("titleText was not trimmed: %q", got)
		}
		if limit > 0 && utf8.RuneCountInString(got) > limit {
			t.Fatalf("titleText rune count %d exceeded limit %d: %q", utf8.RuneCountInString(got), limit, got)
		}
		for _, r := range got {
			if !unicode.IsPrint(r) {
				t.Fatalf("titleText leaked non-printable rune %U in %q", r, got)
			}
		}

		// 2. windowTitle invariants across all modes.
		session := &daemon.Session{ID: id, Title: title}
		if off := windowTitle(titleOff, session); off != "" {
			t.Fatalf("titleOff returned non-empty %q", off)
		}
		for _, mode := range []titleMode{titleName, titleWithID} {
			wt := windowTitle(mode, session)
			if !utf8.ValidString(wt) {
				t.Fatalf("windowTitle produced invalid UTF-8: %q", wt)
			}
			for _, r := range wt {
				if !unicode.IsPrint(r) {
					t.Fatalf("windowTitle leaked non-printable rune %U in %q", r, wt)
				}
			}
		}

		// 3. parseAppleScriptHex invariants and round-trip.
		decoded, err := parseAppleScriptHex(appleRaw)
		if err == nil && len(decoded) == 0 {
			t.Fatalf("parseAppleScriptHex succeeded with empty output for %q", appleRaw)
		}
		if len(appleRaw) > 0 && len(appleRaw) <= 2048 {
			wrapped := []byte("«data PNGf" + hex.EncodeToString(appleRaw) + "»")
			rt, rtErr := parseAppleScriptHex(wrapped)
			if rtErr != nil || !bytes.Equal(rt, appleRaw) {
				t.Fatalf("parseAppleScriptHex round-trip failed: err=%v len=%d want=%d", rtErr, len(rt), len(appleRaw))
			}
		}
	})
}
