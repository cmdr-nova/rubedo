package clipboard

import (
	"encoding/base64"
	"errors"
	"fmt"
	"strings"

	"albedo/cli/internal/terminalclient/media"
)

const (
	maxClipboardChunk  = 16 << 10
	maxClipboardPacket = 1024 + (maxClipboardChunk+2)/3*4
)

type Reader struct {
	id       string
	probing  bool
	mime     string
	data     []byte
	received int
	started  bool
}

// Begin starts a probe or read if no request is pending.
func (r *Reader) Begin(id string, probe bool) bool {
	if r.id != "" {
		return false
	}
	*r = Reader{id: id, probing: probe}
	return true
}

// Active reports whether a request is pending.
func (r *Reader) Active() bool { return r.id != "" }

// Probing reports whether the pending request is a capability probe.
func (r *Reader) Probing() bool { return r.probing }

// Matches reports whether the response belongs to the pending request.
func (r *Reader) Matches(id string) bool { return r.id != "" && r.id == id }

// Reset cancels a pending request.
func (r *Reader) Reset() { *r = Reader{} }

// Take completes a request and returns its assembled data.
func (r *Reader) Take() []byte { data := r.data; r.Reset(); return data }

// Accept processes a terminal OSC response, reporting whether it was handled and finished.
func (r *Reader) Accept(msg string) (handled, done bool, err error) {
	packet, ok := strings.CutPrefix(msg, "\x1b]5522;")
	if !ok {
		return false, false, nil
	}
	packet = strings.TrimSuffix(strings.TrimSuffix(packet, "\x1b\\"), "\a")
	metadata, payload, _ := strings.Cut(packet, ";")
	if len(metadata) > 1024 {
		return true, false, nil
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
	if r.id == "" || r.probing || fields["type"] != "read" || (fields["id"] != "" && fields["id"] != r.id) {
		return true, false, nil
	}
	if len(packet) > maxClipboardPacket {
		return true, true, errors.New("oversized terminal clipboard response")
	}
	done, err = r.accept(fields, payload)
	if done {
		return true, true, err
	}
	return true, false, nil
}

func (r *Reader) accept(fields map[string]string, payload string) (bool, error) {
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

func (r *Reader) acceptData(encodedMime, payload string) (bool, error) {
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
	if r.received+len(data) > media.MaxClipBytes {
		return true, fmt.Errorf("clipboard image exceeds the %d MiB a paste may hold", media.MaxClipBytes>>20)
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
