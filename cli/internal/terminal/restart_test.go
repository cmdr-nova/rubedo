package terminal

import (
	"context"
	"errors"
	"io"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
)

// Real-daemon PTY tests cover approval. This checks cancellation while input is
// blocked, where a leaked reader would otherwise survive the caller's wait.
func TestRestartConfirmationCancelsBlockedInput(t *testing.T) {
	input, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = input.Close() }()
	defer func() { _ = writer.Close() }()
	output := &promptSignal{ready: make(chan struct{})}
	service := Service{In: input, Out: output, Capable: true}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	result := make(chan error, 1)
	go func() {
		approved, err := service.ConfirmRestart(ctx, daemon.ConnectionSnapshot{Pid: 42}, daemon.BuildIdentity{})
		if approved {
			result <- errors.New("cancellation approved restart")
			return
		}
		result <- err
	}()
	select {
	case <-output.ready:
	case err := <-result:
		t.Fatalf("confirmation exited before waiting: %v", err)
	case <-time.After(30 * time.Second):
		t.Fatal("confirmation did not begin reading input")
	}
	cancel()
	select {
	case err := <-result:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("want canceled confirmation, got %v", err)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("confirmation kept waiting after cancellation")
	}
}

type promptSignal struct {
	ready chan struct{}
	once  sync.Once
}

func (s *promptSignal) Write(data []byte) (int, error) {
	// Bubble Tea starts the input program with terminal control sequences.
	if strings.Contains(string(data), "\x1b") {
		s.once.Do(func() { close(s.ready) })
	}
	return len(data), nil
}

// What the restart prompt decides from each answer (docs/daemon-lifecycle.md,
// "Connection flow"): no terminal keeps the daemon without asking; an empty
// or other answer keeps it; y or yes restarts it; ^C, ^D and Esc cancel the
// command. The real prompt's yes is the upgrade journey's in e2e.
func TestRestartConfirmationDecidesFromTheAnswer(t *testing.T) {
	for _, tc := range []struct {
		name     string
		capable  bool
		input    string
		restart  bool
		canceled bool
	}{
		{name: "no terminal", input: "y\r"},
		{name: "empty", capable: true, input: "\r"},
		{name: "no", capable: true, input: "n\r"},
		{name: "other", capable: true, input: "maybe\r"},
		{name: "y", capable: true, input: "y\r", restart: true},
		{name: "YES", capable: true, input: "YES\r", restart: true},
		{name: "edited to y", capable: true, input: "n\x7fy\r", restart: true},
		{name: "ctrl+c", capable: true, input: "y\x03", canceled: true},
		{name: "ctrl+d", capable: true, input: "\x04", canceled: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			input, writer, err := os.Pipe()
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = input.Close() }()
			go func() {
				_, _ = writer.Write([]byte(tc.input))
			}()
			defer func() { _ = writer.Close() }()
			service := Service{In: input, Out: io.Discard, Capable: tc.capable}
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			restart, err := service.ConfirmRestart(ctx, daemon.ConnectionSnapshot{Pid: 42}, daemon.BuildIdentity{Digest: "a"})
			// A cancellation is an error and never a yes, even after a typed y.
			if tc.canceled {
				if !errors.Is(err, context.Canceled) || restart {
					t.Fatalf("answer %q: restart=%v err=%v, want a cancellation", tc.input, restart, err)
				}
				return
			}
			if restart != tc.restart || err != nil {
				t.Fatalf("answer %q: restart=%v err=%v", tc.input, restart, err)
			}
		})
	}
}
