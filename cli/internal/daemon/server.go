package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"net/http"
	"os"
	"syscall"
	"time"

	"albedo/cli/internal/daemon/protocol"
)

const ProtocolVersion = 4

type ServerInfo struct {
	Capabilities map[string]int64
	State        string
	InstanceID   string
	Build        string
	Digest       string
	APIDigest    string
	Notices      []ServerNotice
	Pid          int
	Protocol     int
}
type ServerNotice struct{ ID, Kind, Message string }

func decodeServer(body []byte) (ServerInfo, error) {
	var server protocol.Server
	if err := decodeRequired(body, &server); err != nil {
		return ServerInfo{}, &ProtocolError{Code: "invalid_server", Operation: "read server", Cause: err}

	}
	if server.InstanceID == "" || server.Protocol <= 0 || server.Capabilities == nil || (server.State != "ready" && server.State != "draining") {
		return ServerInfo{}, &ProtocolError{Code: "invalid_server", Operation: "read server", Cause: errors.New("missing daemon identity, protocol, state, or capabilities")}
	}
	var pid int
	if server.Pid != nil {
		if *server.Pid <= 0 || *server.Pid > math.MaxInt32 {
			return ServerInfo{}, &ProtocolError{Code: "invalid_server", Operation: "read server", Cause: errors.New("invalid daemon process id")}
		}
		pid = int(*server.Pid)
	}
	return ServerInfo{Pid: pid, State: server.State, Protocol: int(server.Protocol), InstanceID: server.InstanceID, Capabilities: server.Capabilities, Build: value(server.Build), Digest: value(server.Digest), APIDigest: value(server.APIDigest), Notices: noticeValues(server.Notices)}, nil

}

type GlobalExtension = protocol.GlobalExtension

// GlobalExtensions lists installed extensions and their global enablement,
// independently of any session override.
func GlobalExtensions(ctx context.Context, conn *Connection) ([]GlobalExtension, error) {
	var server protocol.Server
	err := executeRead(ctx, conn, operation{Name: "read global extensions", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewGetServerRequest(base, &protocol.GetServerParams{Include: new("extensions")})
	}, Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &server) })
	return server.ExtensionInventory, err
}

func ProbeServer(ctx context.Context, conn *Connection) (ServerInfo, error) {
	if conn == nil {
		return ServerInfo{}, errors.New("not connected to Albedo")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	body, err := requestBytes(ctx, conn, operation{Name: "read server", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewGetServerRequest(base, nil)
	}, Policy: noRecovery}, responseLimits{successStatus: 200, bodyBytes: 1048576, errorBytes: 65536})
	if err != nil {
		return ServerInfo{}, err
	}
	return decodeServer(body)
}

func CheckCompatible(server ServerInfo) error {
	failure := &CompatibilityError{Version: server.Protocol}
	for _, name := range []string{"durable_inputs", "session_replay", "collection_invalidation", "tool_progress"} {
		minimum := int64(1)
		if name == "session_replay" {
			minimum = 2
		}
		if server.Capabilities[name] < minimum {
			failure.MissingCapabilities = append(failure.MissingCapabilities, name)
		}
	}
	if server.Protocol != ProtocolVersion || len(failure.MissingCapabilities) > 0 {
		return failure
	}
	if server.State != "ready" {
		return &APIError{StatusCode: 503, Code: "server_draining", Message: "the daemon is draining"}
	}
	return nil
}

func Attach(ctx context.Context, snapshot ConnectionSnapshot, rediscover Rediscovery) (*Connection, error) {
	if snapshot.Port < 1 || snapshot.Port > 65535 || snapshot.Token == "" {
		return nil, &ProtocolError{Code: "invalid_endpoint", Operation: "attach daemon", Cause: errors.New("daemon endpoint requires a valid port and token")}
	}
	conn := NewConnection(snapshot, rediscover)
	server, err := ProbeServer(ctx, conn)
	if err == nil {
		err = CheckCompatible(server)
	}
	if err == nil && snapshot.InstanceID != "" {
		changedInstance := server.InstanceID != snapshot.InstanceID
		changedPID := snapshot.Pid > 0 && server.Pid > 0 && server.Pid != snapshot.Pid
		if changedInstance || changedPID {
			err = &ProtocolError{Code: "target_changed", Operation: "attach daemon", Cause: errors.New("daemon identity changed since discovery")}
		}
	}
	if err != nil {
		conn.HTTPClient().CloseIdleConnections()
		return nil, err
	}
	snapshot.Version, snapshot.Build, snapshot.Digest, snapshot.InstanceID = server.Protocol, server.Build, server.Digest, server.InstanceID
	conn.state.Store(&connectionState{endpoint: snapshot, capabilities: maps.Clone(server.Capabilities), apiDigest: server.APIDigest})

	return conn, nil
}

// APIMismatchError names a daemon serving a different HTTP contract than the
// one this client was generated from, whose responses its decoders may reject.
type APIMismatchError struct{ Daemon, Client string }

func (e *APIMismatchError) Error() string {
	return fmt.Sprintf("the running daemon serves a different API than this albedo CLI was built for (daemon %.12s, CLI %.12s). "+
		"If the CLI is the older one, rebuild it from the daemon's checkout (go -C cli install ./cmd/albedo...); "+
		"if the daemon is, restart it (albedo daemon --stop, then run albedo again)", e.Daemon, e.Client)
}

// CheckAPI refuses an attached daemon that reports another contract digest.
// Daemons that predate the digest report none and are not refused. Stopping a
// daemon does not need it, so only connections that use the API check.
func CheckAPI(conn *Connection) error {
	state := conn.state.Load()
	if state == nil || state.apiDigest == "" || state.apiDigest == protocol.APIDigest {
		return nil
	}
	return &APIMismatchError{Daemon: state.apiDigest, Client: protocol.APIDigest}
}

// StopDaemon drains the daemon. Its kernels keep running for the next daemon
// unless stopKernels ends them too.
func StopDaemon(ctx context.Context, conn *Connection, stopKernels bool) error {
	instanceID := conn.Snapshot().InstanceID
	if instanceID == "" {
		server, err := ProbeServer(ctx, conn)
		if err != nil {
			return err
		}
		instanceID = server.InstanceID
	}
	request := protocol.ShutdownRequest{InstanceID: instanceID}
	// Older daemons reject unknown fields, so a plain stop leaves this one out.
	// Saving every session's variables takes longer than a plain stop's
	// default drain, so it asks for the longest one the daemon allows.
	if stopKernels {
		longest := int64(30_000)
		request.StopKernels, request.TimeoutMs = &stopKernels, &longest
	}
	return executeMutation(ctx, conn, operation{Name: "stop daemon", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewShutdownServerRequestWithBody(base, "application/json", body)
	}, Body: request, Policy: noRecovery}, []int{202}, func(data []byte, _ int) error {
		var reply protocol.Shutdown
		if err := json.Unmarshal(data, &reply); err != nil {
			return err
		}
		if reply.InstanceID != instanceID || reply.State != "draining" {
			return fieldError("shutdown")
		}
		return nil
	})
}

// WaitForExit waits up to 35 seconds for a local daemon process to exit.
func WaitForExit(parent context.Context, pid int) error {
	if pid <= 0 {
		return errors.New("cannot wait for a daemon without its process id")
	}
	ctx, cancel := context.WithTimeout(parent, 35*time.Second)
	defer cancel()
	process, err := os.FindProcess(pid)
	if err != nil {
		return err
	}
	defer process.Release()
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	for {
		err := process.Signal(syscall.Signal(0))
		if errors.Is(err, os.ErrProcessDone) || errors.Is(err, syscall.ESRCH) {
			return nil
		}
		if err != nil && !errors.Is(err, syscall.EPERM) {
			return fmt.Errorf("checking daemon %d: %w", pid, err)
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("daemon %d did not exit after shutdown; check daemon.log before retrying: %w", pid, ctx.Err())
		case <-ticker.C:
		}
	}
}

func noticeValues(rows []struct {
	ID      string `json:"id"`
	Kind    string `json:"kind"`
	Message string `json:"message"`
}) []ServerNotice {
	result := []ServerNotice{}
	for _, row := range rows {
		result = append(result, ServerNotice{ID: row.ID, Kind: row.Kind, Message: row.Message})
	}
	return result
}
func DismissServerNotices(ctx context.Context, conn *Connection, etag string, ids []string) error {
	var change protocol.UISettingsChange
	err := patchSettingsGroup(ctx, conn, "ui", etag, protocol.UISettingsPatch{DismissedNotices: protocol.SetPatch(nonNil(ids))}, &change)
	return err
}

// SaveWebAllow keeps the networks `albedo web` serves to, for its next start.
func SaveWebAllow(ctx context.Context, conn *Connection, etag string, networks []string) error {
	var change protocol.UISettingsChange
	return patchSettingsGroup(ctx, conn, "ui", etag, protocol.UISettingsPatch{WebAllow: protocol.SetPatch(nonNil(networks))}, &change)
}

// SaveProxyAllow keeps the networks `albedo proxy` serves to, for its next start.
func SaveProxyAllow(ctx context.Context, conn *Connection, etag string, networks []string) error {
	var change protocol.UISettingsChange
	return patchSettingsGroup(ctx, conn, "ui", etag, protocol.UISettingsPatch{ProxyAllow: protocol.SetPatch(nonNil(networks))}, &change)
}

// BuildIdentity identifies daemon code by its label and content digest.
type BuildIdentity struct {
	Build  string
	Digest string
}

// BuildMismatch offers a restart unless matching digests, or matching labels
// when digests are unavailable, establish that the code is the same.
func BuildMismatch(running, selected BuildIdentity) bool {
	if running.Digest != "" && selected.Digest != "" {
		return running.Digest != selected.Digest
	}
	if running.Build != "" && selected.Build != "" {
		return running.Build != selected.Build
	}
	return true
}
