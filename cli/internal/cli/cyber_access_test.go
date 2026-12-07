// Cobra must reject invalid access intent before even obtaining a connection.
// E2E cannot observe an attempted lazy connection when parsing should fail.
package cli

import (
	"context"
	"errors"
	"io"
	"strings"
	"testing"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
)

func TestCyberAccessFlagsRejectBeforeConnection(t *testing.T) {
	for _, args := range [][]string{
		{"--cyber-access=daybreak_blue"},
		{"--prompt=x", "--cyber-access=daybreak_red"},
		{"--prompt=x", "--cyber-access="},
		{"--prompt=x", "--cyber-access=blue"},
		{"new", "--cyber-access=daybreak_red"},
		{"new", "--cyber-access="},
		{"resume", "some-id", "--cyber-access=standard"},
	} {
		calls := 0
		deps := Dependencies{Application: &app.Service{Connect: func(context.Context) (*daemon.Connection, error) {
			calls++
			return nil, errors.New("unexpected connection")
		}}}
		command := NewRoot
		if args[0] == "new" || args[0] == "resume" {
			command = TUIRoot
		}
		err := ExecuteComponent(t.Context(), command, args, deps, Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard})
		if err == nil || calls != 0 {
			t.Fatalf("%v: err=%v connections=%d", args, err, calls)
		}
	}
}
