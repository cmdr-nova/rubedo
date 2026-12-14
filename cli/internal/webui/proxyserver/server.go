// Package proxyserver forwards only the proxy extension's public routes.
package proxyserver

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httputil"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/webui"
)

func KeyPath() string { return filepath.Join(config.HomeDir(), "proxy-key") }

const (
	// An oversized body is read and discarded, up to drainLimit bytes and for
	// at most drainTimeout, before the 413 goes out: clients that write their
	// whole body before reading would otherwise see a reset, not the answer.
	drainLimit   int64 = 128_000_000
	drainTimeout       = 30 * time.Second
)

// LoadKey creates or reads the home's private proxy key; rotate replaces it atomically.
func LoadKey(rotate bool) (string, error) {
	path := KeyPath()
	if !rotate {
		key, err := readKey()
		if err == nil {
			return key, os.Chmod(path, 0o600)
		}
		if !errors.Is(err, os.ErrNotExist) {
			return "", err
		}
	}
	raw := make([]byte, 24)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	key := hex.EncodeToString(raw)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return "", err
	}
	if !rotate {
		root, err := os.OpenRoot(filepath.Dir(path))
		if err != nil {
			return "", err
		}
		f, err := root.OpenFile(filepath.Base(path), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		_ = root.Close()
		if errors.Is(err, os.ErrExist) {
			return readKey()
		}
		if err != nil {
			return "", err
		}
		_, err = f.WriteString(key)
		return key, errors.Join(err, f.Close())
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".proxy-key-*")
	if err != nil {
		return "", err
	}
	defer func() { _ = os.Remove(f.Name()) }()
	_, err = f.WriteString(key)
	if err = errors.Join(err, f.Close()); err != nil {
		return "", err
	}
	return key, os.Rename(f.Name(), path)
}

func readKey() (string, error) {
	raw, err := os.ReadFile(KeyPath())
	if err != nil {
		return "", err
	}
	key := string(raw)
	if _, err := hex.DecodeString(key); err != nil || len(key) != 48 {
		return "", fmt.Errorf("invalid proxy key in %s; use albedo proxy --new-key", KeyPath())
	}
	return key, nil
}

type Server struct {
	*webui.Access

	upstream  webui.Upstream
	proxy     *httputil.ReverseProxy
	logger    *log.Logger
	bodyLimit int64
}

func New(upstream webui.Upstream, output io.Writer) *Server {
	s := &Server{Access: webui.NewAccess(), upstream: upstream}
	if output != nil {
		s.logger = log.New(output, "", 0)
	}
	s.proxy = &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			endpoint := s.upstream.Snapshot()
			pr.SetURL(webui.Loopback(endpoint.Port))
			pr.Out.Host = pr.Out.URL.Host
			pr.Out.URL.Path = "/extensions/proxy" + pr.In.URL.Path
			pr.Out.URL.RawPath = ""
			for _, header := range []string{"Origin", "Cookie", "Referer", "Forwarded", "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto", "X-Api-Key"} {
				pr.Out.Header.Del(header)
			}
			pr.Out.Header.Set("Authorization", "Bearer "+endpoint.Token)
		},
		FlushInterval: -1,
		ModifyResponse: func(response *http.Response) error {
			response.Header.Del("Set-Cookie")
			response.Header.Del("Authorization")
			if response.StatusCode == http.StatusUnauthorized {
				return errors.New("daemon endpoint changed")
			}
			return nil
		},
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, _ error) {
			if r.Context().Err() != nil {
				return
			}
			s.refresh(r.Context())
			writeError(w, http.StatusServiceUnavailable, "api_error", "the albedo daemon isn't running on this machine. start it by running albedo there, then retry.")
		},
	}
	return s
}

// LimitBodies refuses request bodies over limit bytes with 413. Zero, the
// default, forwards a body of any size.
func (s *Server) LimitBodies(limit int64) { s.bodyLimit = limit }

func (s *Server) refresh(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	_ = s.upstream.Follow(ctx)
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	started := time.Now()
	response := &statusWriter{ResponseWriter: w, status: http.StatusOK}
	model := "-"
	if s.logger != nil {
		defer func() {
			s.logger.Printf("%q %d %s", model, response.status, time.Since(started).Round(time.Millisecond))
		}()
	}
	if !s.Accept(r) {
		writeError(response, http.StatusForbidden, "permission_error", "host, origin or network is not allowed")
		return
	}
	if r.URL.EscapedPath() != r.URL.Path {
		http.NotFound(response, r)
		return
	}
	known, methods := route(r.URL.Path)
	if !known {
		http.NotFound(response, r)
		return
	}
	if !slices.Contains(methods, r.Method) {
		response.Header().Set("Allow", strings.Join(methods, ", "))
		response.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	key, err := readKey()
	if err != nil || !validProxyKey(r, key) {
		response.Header().Set("WWW-Authenticate", "Bearer")
		writeError(response, http.StatusUnauthorized, "authentication_error", "proxy API key required")
		return
	}
	if r.Method == http.MethodPost {
		named, ok := s.admitBody(response, r)
		if !ok {
			return
		}
		model = named
	}
	s.proxy.ServeHTTP(response, r)
}

// admitBody refuses a body over the limit, if one is set, and reads whole one
// of unknown length under a limit or one the request log names the model of.
// Any other streams through to the daemon. It answers the model the body
// names, or "-".
func (s *Server) admitBody(w http.ResponseWriter, r *http.Request) (string, bool) {
	limited := s.bodyLimit > 0
	if limited && r.ContentLength > s.bodyLimit {
		s.refuseOversized(w, r)
		return "", false
	}
	if s.logger == nil && (r.ContentLength >= 0 || !limited) {
		return "-", true
	}
	var reader io.Reader = r.Body
	if limited {
		reader = io.LimitReader(r.Body, s.bodyLimit+1)
	}
	body, err := io.ReadAll(reader)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "could not read request body")
		return "", false
	}
	if limited && int64(len(body)) > s.bodyLimit {
		s.refuseOversized(w, r)
		return "", false
	}
	r.Body = io.NopCloser(bytes.NewReader(body))
	var request struct {
		Model string `json:"model"`
	}
	if json.Unmarshal(body, &request) != nil {
		return "-", true
	}
	return request.Model[:min(len(request.Model), 256)], true
}

// validProxyKey reports whether the request carries the proxy key as a bearer
// token or, as Anthropic's clients send it, in x-api-key.
func validProxyKey(r *http.Request, key string) bool {
	bearer := subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+key))
	apiKey := subtle.ConstantTimeCompare([]byte(r.Header.Get("X-Api-Key")), []byte(key))
	return bearer|apiKey == 1
}

// refuseOversized answers 413 once the rest of the body is discarded, within
// drainLimit and drainTimeout.
func (s *Server) refuseOversized(w http.ResponseWriter, r *http.Request) {
	_ = http.NewResponseController(w).SetReadDeadline(time.Now().Add(drainTimeout))
	_, _ = io.Copy(io.Discard, io.LimitReader(r.Body, min(4*s.bodyLimit, drainLimit)))
	w.Header().Set("Connection", "close")
	writeError(w, http.StatusRequestEntityTooLarge, "request_too_large", fmt.Sprintf("request body exceeds %d bytes", s.bodyLimit))
}

// route reports whether a path is one the proxy serves, and which methods it
// takes: the model list or one model's entry (a model id may contain slashes
// but no dot segments), chat completions, Messages, Responses, and the files.
func route(route string) (bool, []string) {
	switch {
	case route == "/v1/models":
		return true, []string{http.MethodGet}
	case strings.HasPrefix(route, "/v1/models/") && path.Clean(route) == route:
		return true, []string{http.MethodGet}
	case route == "/v1/chat/completions", route == "/v1/messages", route == "/v1/responses":
		return true, []string{http.MethodPost}
	case route == "/v1/files":
		return true, []string{http.MethodGet, http.MethodPost}
	case strings.HasPrefix(route, "/v1/files/") && fileID(strings.TrimPrefix(route, "/v1/files/")):
		return true, []string{http.MethodGet, http.MethodDelete}
	}
	return false, nil
}

// fileID reports whether id is one path segment of letters, digits, _ and -.
func fileID(id string) bool {
	return id != "" && strings.IndexFunc(id, func(char rune) bool {
		return !idChar(char)
	}) < 0
}

func idChar(char rune) bool {
	return char >= 'A' && char <= 'Z' || char >= 'a' && char <= 'z' || char >= '0' && char <= '9' || char == '_' || char == '-'
}

// apiError is an error body both OpenAI clients (error.message) and
// Anthropic clients (type, error.type) read.
type apiError struct {
	Type  string `json:"type"`
	Error struct {
		Type    string  `json:"type"`
		Message string  `json:"message"`
		Code    *string `json:"code"`
		Param   *string `json:"param"`
	} `json:"error"`
}

func writeError(w http.ResponseWriter, status int, kind, message string) {
	body := apiError{Type: "error"}
	body.Error.Type = kind
	body.Error.Message = message
	encoded, err := json.Marshal(body)
	if err != nil {
		http.Error(w, message, status)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(append(encoded, '\n'))
}

type statusWriter struct {
	http.ResponseWriter

	status int
}

func (w *statusWriter) WriteHeader(status int) {
	w.status = status
	w.ResponseWriter.WriteHeader(status)
}
func (w *statusWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }
