package screenstate

import (
	"context"
	"errors"
	"net/url"

	"albedo/cli/internal/daemon"
)

// ReadError is a failed read in the words a footer can show.
type ReadError struct{ Cause error }

func (e ReadError) Error() string { return ReadFailure(e.Cause) }
func (e ReadError) Unwrap() error { return e.Cause }

// Unreachable is a read that could not reach the daemon at all, in the words
// every screen gives a connection that is not there.
const Unreachable = "daemon connection unavailable"

// ReadFailure is why a read failed, in the words a footer has room for. A dial
// that fails is said the way every screen says it, without the URL and socket
// the transport's sentence would name; the daemon's own message is written to be
// read, so it is shown as it comes.
func ReadFailure(err error) string {
	switch {
	case err == nil:
		return ""
	case errors.Is(err, context.DeadlineExceeded):
		return "the daemon didn't answer in time"
	}
	if _, dial := errors.AsType[*url.Error](err); dial {
		return Unreachable
	}
	if _, garbled := errors.AsType[*daemon.ProtocolError](err); garbled {
		return "couldn't read what the daemon answered"
	}
	return err.Error()
}
