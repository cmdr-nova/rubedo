package daemon

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"slices"
	"strings"
	"syscall"
	"time"
)

// retryPolicy controls application recovery. Audited read-only GET requests
// may also be recovered internally by net/http on a reused connection.
type retryPolicy uint8

const (
	noRecovery retryPolicy = iota
	readRecovery
	authRecovery
	receiptRecovery
)

type operation struct {
	BuildRequest func(string, io.Reader) (*http.Request, error)
	Handle       *OperationHandle
	Body         any
	Name         string
	Method       string
	Path         string
	Policy       retryPolicy
	Headers      http.Header
	Validator    *string
	Timeout      time.Duration
	Capability   string
}

func (c *Connection) operationEndpoint(op operation) (ConnectionSnapshot, error) {
	if c == nil {
		return ConnectionSnapshot{}, errors.New("not connected to Albedo")
	}
	state := c.state.Load()
	if state == nil {
		return ConnectionSnapshot{}, errors.New("not connected to Albedo")
	}
	if op.Capability != "" {
		if state.capabilities == nil {
			return ConnectionSnapshot{}, &ProtocolError{Code: "not_attached", Operation: op.Name, Cause: errors.New("attach to the daemon before invoking optional APIs")}
		}
		if state.capabilities[op.Capability] < 1 {
			feature := "for this command"
			if op.Capability == "provider_auth" {
				feature = "for provider sign-in"
			}
			return ConnectionSnapshot{}, &UpgradeRequiredError{Feature: feature}
		}
	}
	return state.endpoint, nil
}

func (c *Connection) capability(name string) int64 {
	if state := c.state.Load(); state != nil {
		return state.capabilities[name]
	}
	return 0
}

func newHTTPClient() *http.Client {
	return &http.Client{
		Transport:     codingTransport{base: &http.Transport{Proxy: http.ProxyFromEnvironment}},
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func isConnectionError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.ECONNREFUSED) ||
		errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.EPIPE) ||
		errors.Is(err, net.ErrClosed) {
		return true
	}
	_, ok := errors.AsType[*net.OpError](err)
	return ok
}

// responseLimits preserves each endpoint's accepted status and bounded reads.
// A zero successStatus accepts any 2xx response.
type responseLimits struct {
	status          *int
	successStatuses []int
	successStatus   int
	bodyBytes       int64
	errorBytes      int64
}

// operationRequest binds the address and credentials to one immutable snapshot.
func operationRequest(ctx context.Context, snapshot ConnectionSnapshot, operation operation, payload []byte) (*http.Request, error) {
	var reader io.Reader
	if payload != nil {
		reader = bytes.NewReader(payload)
	}
	base := fmt.Sprintf("http://127.0.0.1:%d/", snapshot.Port)
	var req *http.Request
	var err error
	if operation.BuildRequest != nil {
		req, err = operation.BuildRequest(base, reader)
		if err == nil {
			req = req.WithContext(ctx)
		}
	} else {
		req, err = http.NewRequestWithContext(ctx, operation.Method, strings.TrimSuffix(base, "/")+operation.Path, reader)
	}
	if err != nil {
		return nil, err
	}
	if req.Header.Get("Content-Type") == "" {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Accept", "application/json")
	for name, values := range operation.Headers {
		req.Header[name] = slices.Clone(values)
	}
	if snapshot.Token != "" {
		req.Header.Set("Authorization", "Bearer "+snapshot.Token)
	}
	// A mutation must never become replayable through net/http's pooled-connection retry.
	// Explicit application recovery constructs a fresh request from payload instead.
	if operation.Policy != readRecovery {
		req.GetBody = nil
	}
	return req, nil
}

type rawBody []byte

func encodeOperation(operation operation) ([]byte, error) {
	if operation.Body == nil {
		return nil, nil
	}
	if raw, ok := operation.Body.(rawBody); ok {
		return raw, nil
	}
	return json.Marshal(operation.Body)
}

func recoverOperation(ctx context.Context, conn *Connection, operation operation, snapshot ConnectionSnapshot, failure error, attempt int) (bool, error) {
	if attempt != 0 || operation.Policy == noRecovery || ctx.Err() != nil {
		return false, nil //nolint:nilerr // caller joins ctx.Err() with the original failure when recovery is declined
	}
	apiError, rejected := errors.AsType[*APIError](failure)
	authRefusal := rejected && apiError.StatusCode == http.StatusUnauthorized && apiError.Code == "authentication_required"
	if !authRefusal && (operation.Policy != readRecovery || !isConnectionError(failure)) {
		return false, nil
	}
	if conn.rediscover == nil {
		return false, nil
	}
	if err := conn.Refresh(ctx); err != nil {
		return false, errors.Join(failure, err)
	}
	latest := conn.Snapshot()
	return !authRefusal || latest.Port != snapshot.Port || latest.Token != snapshot.Token, nil
}

func uncertainOperation(operation operation, failure error) error {
	if operation.Policy == readRecovery || operation.Method == http.MethodGet {
		return failure
	}
	return &UncertainOutcomeError{Operation: operation.Name, Cause: failure, Handle: operation.Handle}
}

// requestBytes owns every response until its bounded body has been read.
func requestBytes(ctx context.Context, conn *Connection, operation operation, limits responseLimits) ([]byte, error) {
	payload, err := encodeOperation(operation)
	if err != nil {
		return nil, err
	}
	for attempt := range 2 {
		req, snapshot, err := prepareOperationRequest(ctx, conn, operation, payload)
		if err != nil {
			return nil, err
		}
		operation.Method = req.Method
		res, err := conn.HTTPClient().Do(req)
		if err != nil {
			recovered, retryErr := retryOrJoinCanceled(ctx, conn, operation, snapshot, err, attempt)
			if recovered {
				continue
			}
			return nil, uncertainOperation(operation, retryErr)
		}
		body, success, err := readOperationResponse(res, operation, limits)
		_ = res.Body.Close()
		if err == nil {
			return body, nil
		}
		recovered, retryErr := retryOrJoinCanceled(ctx, conn, operation, snapshot, err, attempt)
		if recovered {
			continue
		}
		if success || res.StatusCode >= 500 {
			return nil, uncertainOperation(operation, retryErr)
		}
		return nil, retryErr
	}
	panic("unreachable retry budget")
}

func prepareOperationRequest(ctx context.Context, conn *Connection, operation operation, payload []byte) (*http.Request, ConnectionSnapshot, error) {
	if canceled := ctx.Err(); canceled != nil {
		return nil, ConnectionSnapshot{}, canceled
	}
	snapshot, err := conn.operationEndpoint(operation)
	if err != nil {
		return nil, ConnectionSnapshot{}, err
	}
	sent, encoding := requestBody(conn, payload)
	req, err := operationRequest(ctx, snapshot, operation, sent)
	if err != nil {
		return nil, ConnectionSnapshot{}, err
	}
	if encoding != "" {
		req.Header.Set("Content-Encoding", encoding)
	}
	if canceled := ctx.Err(); canceled != nil {
		return nil, ConnectionSnapshot{}, canceled
	}
	return req, snapshot, nil
}

func retryOrJoinCanceled(ctx context.Context, conn *Connection, operation operation, snapshot ConnectionSnapshot, failure error, attempt int) (bool, error) {
	recovered, recoveryErr := recoverOperation(ctx, conn, operation, snapshot, failure, attempt)
	if recoveryErr != nil {
		return false, recoveryErr
	}
	if recovered {
		return true, nil
	}
	if canceled := ctx.Err(); canceled != nil {
		return false, errors.Join(failure, canceled)
	}
	return false, failure
}

func responseSucceeded(statusCode int, limits responseLimits) bool {
	if len(limits.successStatuses) > 0 {
		return slices.Contains(limits.successStatuses, statusCode)
	}
	return (limits.successStatus == 0 && statusCode >= 200 && statusCode < 300) || statusCode == limits.successStatus
}

func readOperationResponse(res *http.Response, operation operation, limits responseLimits) ([]byte, bool, error) {
	if limits.status != nil {
		*limits.status = res.StatusCode
	}
	success := responseSucceeded(res.StatusCode, limits)
	if success {
		if operation.Validator != nil {
			*operation.Validator = res.Header.Get("ETag")
		}
		body, err := readBounded(res.Body, limits.bodyBytes)
		if err != nil && operation.Policy != readRecovery {
			err = &ProtocolError{Code: "invalid_response", Operation: operation.Name, Cause: err}
		}
		return body, true, err
	}
	if res.StatusCode >= 200 && res.StatusCode < 300 && operation.Policy != readRecovery {
		return nil, false, invalidResponse(operation, "status", fmt.Errorf("unexpected HTTP status %d", res.StatusCode))
	}
	return nil, false, readHTTPError(res, limits.errorBytes)
}

type streamLimits struct {
	requireSSE bool
	lineBytes  int
	errorBytes int64
}

// Recovery ends as soon as a successful stream is accepted; events are never replayed here.
func scanEventStream(ctx context.Context, conn *Connection, operation operation, limits streamLimits, consume func(*bufio.Scanner) error) error {
	for attempt := range 2 {
		req, snapshot, err := prepareStreamRequest(ctx, conn, operation)
		if err != nil {
			return err
		}
		operation.Method = req.Method
		res, err := conn.HTTPClient().Do(req)
		if err != nil {
			recovered, retryErr := retryOrJoinCanceled(ctx, conn, operation, snapshot, err, attempt)
			if recovered {
				continue
			}
			return retryErr
		}
		if res.StatusCode != http.StatusOK {
			err = readStreamHTTPError(res, limits.errorBytes)
			_ = res.Body.Close()
			recovered, retryErr := retryOrJoinCanceled(ctx, conn, operation, snapshot, err, attempt)
			if recovered {
				continue
			}
			return retryErr
		}
		if err := validateStreamContentType(res, limits.requireSSE); err != nil {
			_ = res.Body.Close()
			return err
		}
		return scanResponseBody(res.Body, limits.lineBytes, consume)
	}
	panic("unreachable retry budget")
}

func prepareStreamRequest(ctx context.Context, conn *Connection, operation operation) (*http.Request, ConnectionSnapshot, error) {
	if err := ctx.Err(); err != nil {
		return nil, ConnectionSnapshot{}, err
	}
	snapshot, err := conn.operationEndpoint(operation)
	if err != nil {
		return nil, ConnectionSnapshot{}, err
	}
	req, err := operationRequest(ctx, snapshot, operation, nil)
	if err != nil {
		return nil, ConnectionSnapshot{}, err
	}
	req.Header.Set("Accept", "text/event-stream")
	return req, snapshot, nil
}

func readStreamHTTPError(res *http.Response, errorBytes int64) error {
	if errorBytes != 0 {
		return readHTTPError(res, errorBytes)
	}
	apiError := &APIError{StatusCode: res.StatusCode}
	if res.StatusCode == http.StatusUnauthorized && strings.HasPrefix(res.Header.Get("WWW-Authenticate"), "Bearer") {
		apiError.Code = "authentication_required"
	}
	return apiError
}

func validateStreamContentType(res *http.Response, requireSSE bool) error {
	if !requireSSE {
		return nil
	}
	mediaType, _, err := mime.ParseMediaType(res.Header.Get("Content-Type"))
	if err != nil || mediaType != "text/event-stream" {
		return streamFailure(StreamProtocol, fmt.Errorf("invalid stream content type %q", res.Header.Get("Content-Type")))
	}
	return nil
}

func scanResponseBody(body io.ReadCloser, lineBytes int, consume func(*bufio.Scanner) error) error {
	defer func() { _ = body.Close() }()
	scanner := bufio.NewScanner(body)
	scanner.Buffer(make([]byte, 64*1024), lineBytes)
	if err := consume(scanner); err != nil {
		return err
	}
	return scanner.Err()
}

func readHTTPError(res *http.Response, limit int64) error {
	body, err := readBounded(res.Body, limit)
	if err != nil {
		return &APIError{StatusCode: res.StatusCode, Cause: err}
	}
	return decodeAPIError(res.StatusCode, body)
}

func readBounded(r io.Reader, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("response exceeds this client's read limit (%d bytes)", limit)
	}
	return data, nil
}
