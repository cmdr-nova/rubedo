package webui

import (
	"bytes"
	"context"
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
)

// A page opened in a tab of its own has no window to post its messages, so
// albedo web posts them for it, as the window beside the chat would
// (extensions/artifacts/README.md). It has no window to hold messages either, so
// past the loop guard they are refused rather than held.

const (
	messageLimit      = 64 << 10 // bytes of one message request
	messagesPerMinute = 5        // messages a minute from one artifact
)

// guard counts each artifact's messages over the last minute.
type guard struct {
	sent map[string][]time.Time
	mu   sync.Mutex
}

// admit records a message unless the artifact is over the limit, and says
// why when it is.
func (g *guard) admit(artifact string, now time.Time) string {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.sent == nil {
		g.sent = map[string][]time.Time{}
	}
	var recent []time.Time
	for _, at := range g.sent[artifact] {
		if now.Sub(at) < time.Minute {
			recent = append(recent, at)
		}
	}
	if len(recent) >= messagesPerMinute {
		return "held: this page sent several messages by itself; open it beside the chat to send more"
	}
	g.sent[artifact] = append(recent, now)
	return ""
}

// message posts a page's message to the chat its artifact came from:
// POST /frame/{id}.{key}/{version}/.albedo/message with {text}. A page
// may still send a `gesture` field, which is ignored.
func (s *Server) message(w http.ResponseWriter, r *http.Request) {
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/frame/"), "/")
	if len(parts) != 4 {
		writeError(w, http.StatusNotFound, "not_found", "no such artifact")
		return
	}
	id, key, found := strings.Cut(parts[0], ".")
	version, err := strconv.Atoi(parts[1])
	if !found || err != nil || version < 1 {
		writeError(w, http.StatusNotFound, "not_found", "no such artifact")
		return
	}
	var body struct {
		Text string `json:"text"`
	}
	if err = json.NewDecoder(io.LimitReader(r.Body, messageLimit)).Decode(&body); err != nil || strings.TrimSpace(body.Text) == "" {
		writeError(w, http.StatusBadRequest, "invalid", "a message is JSON with text")
		return
	}
	var artifact struct {
		Key            string `json:"key"`
		Title          string `json:"title"`
		SessionID      string `json:"session_id"`
		SessionDeleted bool   `json:"session_deleted"`
	}
	status, err := s.call(r.Context(), http.MethodGet, "/extensions/artifacts/items/"+url.PathEscape(id), nil, &artifact)
	if err != nil {
		s.unavailable(r.Context(), w, err)
		return
	}
	if status != http.StatusOK || subtle.ConstantTimeCompare([]byte(key), []byte(artifact.Key)) != 1 {
		writeError(w, http.StatusNotFound, "not_found", "no such artifact")
		return
	}
	if artifact.SessionDeleted {
		writeError(w, http.StatusGone, "session_deleted", "the chat this artifact came from is gone")
		return
	}
	// The page can claim a click behind every message, so no claim counts:
	// every message meets the same limit, as it does beside the chat
	// (web/src/lib/runtime/artifacts.svelte.ts).
	if reason := s.messages.admit(id, time.Now()); reason != "" {
		writeError(w, http.StatusTooManyRequests, "held", reason)
		return
	}
	input, err := inputID()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", err.Error())
		return
	}
	text := fmt.Sprintf("From the artifact “%s” (v%d):\n\n%s", artifact.Title, version, body.Text)
	path := "/sessions/" + url.PathEscape(artifact.SessionID) + "/inputs/" + input
	status, err = s.call(r.Context(), http.MethodPut, path, map[string]string{"kind": "message", "text": text}, nil)
	switch {
	case err != nil:
		s.unavailable(r.Context(), w, err)
	case status != http.StatusAccepted:
		writeError(w, http.StatusBadGateway, "not_sent", fmt.Sprintf("the daemon refused the message (%d)", status))
	default:
		w.WriteHeader(http.StatusNoContent)
	}
}

// call sends one JSON request to the daemon with its token, decoding a
// successful answer into result when there is one.
func (s *Server) call(ctx context.Context, method, path string, body, result any) (int, error) {
	endpoint := s.upstream.Snapshot()
	var payload io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return 0, err
		}
		payload = bytes.NewReader(data)
	}
	request, err := http.NewRequestWithContext(ctx, method, Loopback(endpoint.Port).String()+path, payload) //nolint:gosec // G704: target is always the local daemon loopback origin
	if err != nil {
		return 0, err
	}
	request.Header.Set("Authorization", "Bearer "+endpoint.Token)
	request.Header.Set("Accept", "application/json")
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	response, err := http.DefaultClient.Do(request) //nolint:gosec // G704: request targets the local daemon loopback origin
	if err != nil {
		return 0, err
	}
	defer func() { _ = response.Body.Close() }()
	if result != nil && response.StatusCode < 300 {
		if err := json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(result); err != nil {
			return 0, err
		}
	}
	return response.StatusCode, nil
}

// inputID is a fresh UUIDv7, which the daemon's input route takes as the
// message's identity.
func inputID() (string, error) {
	id, err := uuid.NewV7()
	if err != nil {
		return "", err
	}
	return id.String(), nil
}
