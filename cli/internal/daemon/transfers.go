package daemon

import (
	"context"
	"io"
	"net/http"
	"time"

	"albedo/cli/internal/daemon/protocol"
)

// TransferPreflight says whether a session can move to another daemon, and
// why not when it cannot.
type TransferPreflight struct {
	Bytes  *int64
	Reason string
	// Host is the target daemon's host as it names itself; Home is its
	// albedo home there, where its daemon.json is.
	Host, Home string
	Sessions   []string
	Available  bool
}

// Move is one session's transfer to another daemon, as the source daemon
// drives it.
type Move struct {
	ID, SessionID, Target string
	// State is checking, exporting, copying, activating, active or failed;
	// Reason says why it waits, when it does.
	State, Reason    string
	ErrorCode, Error string
	TargetSessionID  string
	TargetHome       string
	// Lost names what the target could not restore, e.g. "python namespace".
	Lost                  []string
	BytesDone, BytesTotal int64
}

// SessionMoved is the record a moved session keeps on the daemon it left.
type SessionMoved struct {
	At                          time.Time
	Host, Workspace, TransferID string
}

func movedValue(w *protocol.SessionMoved) *SessionMoved {
	if w == nil {
		return nil
	}
	at, _ := time.Parse(time.RFC3339Nano, w.At)
	return &SessionMoved{Host: w.Host, Workspace: w.Workspace, TransferID: w.TransferID, At: at}
}

func moveValue(w protocol.Move) Move {
	m := Move{ID: w.ID, SessionID: w.SessionID, Target: w.Target, State: w.State, Reason: value(w.Reason), BytesDone: w.Progress.BytesDone, BytesTotal: w.Progress.BytesTotal, TargetSessionID: value(w.TargetSessionID), TargetHome: value(w.TargetHome), Lost: w.Lost}
	if w.Error != nil {
		m.ErrorCode, m.Error = w.Error.Code, w.Error.Detail
	}
	return m
}

// PreflightTransfer asks whether session id can move to target
// ([user@]host:/abs). The daemon answers within about ten seconds.
func PreflightTransfer(ctx context.Context, conn *Connection, id, target string) (TransferPreflight, error) {
	var w protocol.TransferPreflight
	err := executeRead(ctx, conn, operation{Name: "check transfer", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewGetTransferPreflightRequest(base, &protocol.GetTransferPreflightParams{SessionID: id, Target: target})
	}, Policy: noRecovery, Timeout: 15 * time.Second}, func(data []byte) error { return decodeRequired(data, &w) })
	if err != nil {
		return TransferPreflight{}, err
	}
	return TransferPreflight{Available: w.Available, Reason: value(w.Reason), Host: w.TargetDaemon.Host, Home: value(w.TargetDaemon.Home), Bytes: w.Bytes, Sessions: w.Sessions}, nil
}

// NewTransferID is the id a client picks for a move, so asking again with it
// joins the same move.
func NewTransferID() (string, error) { return operationID() }

// MoveToDaemon starts moving session id and its descendants to the daemon on
// target's host.
func MoveToDaemon(ctx context.Context, conn *Connection, id, transferID, target string) (Move, error) {
	var w protocol.Move
	err := executeMutation(ctx, conn, operation{Name: "move session", Body: protocol.MoveSessionToDaemonJSONRequestBody{TransferID: transferID, Target: target}, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewMoveSessionToDaemonRequestWithBody(base, id, "application/json", body)
	}, Policy: noRecovery}, []int{200, 202}, func(data []byte, _ int) error { return decodeRequired(data, &w) })
	return moveValue(w), err
}

// GetTransfer reads a move's state.
func GetTransfer(ctx context.Context, conn *Connection, transferID string) (Move, error) {
	var w protocol.Move
	err := executeRead(ctx, conn, operation{Name: "read transfer", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewGetTransferRequest(base, transferID)
	}, Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &w) })
	return moveValue(w), err
}
