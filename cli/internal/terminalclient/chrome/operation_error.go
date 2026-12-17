package chrome

import (
	"errors"
	"net/http"

	"albedo/cli/internal/daemon"
)

func OperationError(err error, failure, guidance string) string {
	if _, uncertain := errors.AsType[*daemon.UncertainOutcomeError](err); uncertain {
		return guidance
	}
	return failure + err.Error()
}

// RefusedConfiguration reports a change the daemon refused because the copy of
// the configuration it was conditional on is no longer the daemon's.
func RefusedConfiguration(err error) bool {
	apiErr, ok := errors.AsType[*daemon.APIError](err)
	return ok && apiErr.StatusCode == http.StatusPreconditionFailed
}

// Notice is a notice in the colour of what it reports: a warning, or a save
// that went through.
func Notice(text string, warns bool) string {
	if warns {
		return DefaultStyles.Warning.Render(text)
	}
	return DefaultStyles.Success.Render(text)
}
