package clipboard

import (
	"bytes"
	"encoding/base64"
	"strings"
	"testing"

	"albedo/cli/internal/terminalclient/media"

	uv "github.com/charmbracelet/ultraviolet"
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
		var m Reader
		if active {
			m = Reader{id: "fuzz-1", probing: probing}
		}
		for _, raw := range []string{pkt1, pkt2, pkt3} {
			before := m
			handled, done, _ := m.Accept(raw)
			if done {
				m.Reset()
			}
			is5522 := strings.HasPrefix(raw, "\x1b]5522;")
			if handled != is5522 {
				t.Fatalf("handled=%v want %v for %q", handled, is5522, raw)
			}
			if !is5522 {
				if done {
					t.Fatalf("non-5522 OSC returned non-nil cmd for %q", raw)
				}
				if m.id != before.id || m.started != before.started || m.received != before.received {
					t.Fatalf("non-5522 OSC mutated clipboard state")
				}
				continue
			}
			if before.id == "" || before.probing {
				if done || m.started != before.started || m.received != before.received {
					t.Fatalf("OSC 5522 mutated inactive/probing clipboard state: before=%+v after=%+v", before, m)
				}
			}
			if done {
				if m.id != "" || m.started || m.received != 0 || len(m.data) != 0 {
					t.Fatalf("finished clipboard read did not reset state: %+v", m)
				}
			}
			if m.received < 0 || m.received > media.MaxClipBytes {
				t.Fatalf("received=%d out of [0, %d]", m.received, media.MaxClipBytes)
			}
			if len(m.data) > m.received {
				t.Fatalf("len(data)=%d exceeds received=%d", len(m.data), m.received)
			}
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

		m := Reader{id: reqID}
		for i, ev := range events {
			handled, done, _ := m.Accept(string(ev))
			wantHandled := strings.HasPrefix(string(ev), "\x1b]5522;")
			if handled != wantHandled {
				t.Fatalf("event %d handled=%v want %v", i, handled, wantHandled)
			}
			if done {
				t.Fatalf("event %d unexpectedly finished clipboard read early", i)
			}
		}
		if !bytes.Equal(m.data, payload) {
			t.Fatalf("reassembled clipboard bytes mismatch: got len=%d want len=%d", len(m.data), len(payload))
		}
		if len(payload) > 0 && m.mime != firstMIME {
			t.Fatalf("mime=%q want %q", m.mime, firstMIME)
		}
		handled, done, _ := m.Accept(string(makePacket("type=read:status=DONE", "")))
		if done {
			m.Reset()
		}
		if !handled || !done {
			t.Fatalf("DONE did not finish clipboard read: cmd=%v handled=%v", done, handled)
		}
		if m.id != "" || len(m.data) != 0 {
			t.Fatalf("DONE did not clear clipboard read state: %+v", m)
		}
	})
}
