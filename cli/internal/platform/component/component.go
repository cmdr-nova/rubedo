// Package component resolves companion executables within one installation.
package component

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"syscall"
)

// ResumeToken removes the pane credential from the inherited environment before
// any services or tools start. Only an exec into the TUI forwards the token.
var ResumeToken = sync.OnceValue(func() string {
	const name = "OSC7577_TOKEN"
	token := os.Getenv(name)
	_ = os.Unsetenv(name)
	if len(token) < 22 || len(token) > 64 || !regexp.MustCompile(`^[A-Za-z0-9_-]+$`).MatchString(token) {
		return ""
	}
	return token
})

type launchError struct {
	cause error
	path  string
	code  int
}

func (e *launchError) Error() string {
	if e.code == 127 {
		return fmt.Sprintf("This Albedo installation is missing %s. Expected it at %s. Reinstall Albedo, or rebuild all five Go executables into the same directory if you built it from source.", filepath.Base(e.path), e.path)
	}
	return fmt.Sprintf("cannot launch %s: %v", e.path, e.cause)
}
func (e *launchError) Unwrap() error { return e.cause }
func ExitCode(err error) int {
	if e, ok := errors.AsType[*launchError](err); ok {
		return e.code
	}
	return 1
}

func Path(role string) (string, error) {
	self, err := os.Executable()
	if err != nil {
		return "", err
	}
	self, err = filepath.EvalSymlinks(self)
	if err != nil {
		return "", err
	}
	return beside(self, role)
}

// beside resolves the role's executable next to self, never through PATH: a
// partial installation fails with 127 for a missing companion and 126 for one
// it cannot run.
func beside(self, role string) (string, error) {
	path := filepath.Join(filepath.Dir(self), "albedo-"+role)
	if _, err := exec.LookPath(path); err != nil {
		code := 126
		if _, statErr := os.Stat(path); errors.Is(statErr, os.ErrNotExist) {
			code = 127
			err = statErr
		}
		return "", &launchError{path: path, cause: err, code: code}
	}
	return path, nil
}

func Exec(role, displayName string, args []string) error {
	path, err := Path(role)
	if err != nil {
		return err
	}
	// Keep the public invocation path for service definitions across upgrades.
	token := ResumeToken()
	const displayNameKey = "ALBEDO_CLI_DISPLAY_NAME="
	env := slices.DeleteFunc(os.Environ(), func(entry string) bool {
		return strings.HasPrefix(entry, displayNameKey)
	})
	env = append(env, displayNameKey+displayName)
	if role == "tui" && token != "" {
		env = append(env, "OSC7577_TOKEN="+token)
	}
	err = syscall.Exec(path, append([]string{os.Args[0]}, args...), env) //nolint:gosec // G204: path is resolved from trusted albedo component binary
	return &launchError{path: path, cause: err, code: 126}
}
