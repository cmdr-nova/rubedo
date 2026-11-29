package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"

	"albedo/cli/internal/webui"
)

// startDetached runs this executable in the background with args. See
// startExecutable.
func startDetached(parent context.Context, args []string, logPath string, ready func(int) bool) error {
	executable, err := os.Executable()
	if err != nil {
		return err
	}
	return startExecutable(parent, executable, args, nil, logPath, ready)
}

// startExecutable waits until the child owns its ready manifest, or stops a
// failed start. env adds to this process's environment.
func startExecutable(parent context.Context, executable string, args, env []string, logPath string, ready func(int) bool) error {
	output, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	defer output.Close()
	child := exec.Command(executable, args...)
	if len(env) > 0 {
		child.Env = append(os.Environ(), env...)
	}
	child.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	child.Stdout, child.Stderr = output, output
	if err := child.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- child.Wait() }()
	ctx, cancel := context.WithTimeout(parent, webGrace)
	defer cancel()
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	for {
		if ready(child.Process.Pid) {
			return nil
		}
		select {
		case err := <-done:
			output, _ := os.ReadFile(logPath)
			return fmt.Errorf("server did not start: %s (%v)", strings.TrimSpace(string(output)), err)
		case <-ctx.Done():
			// The child is this command's own: signal it through its process
			// handle, which never reaches a process that later takes its PID,
			// and let the goroutine above reap it.
			stopChild(child.Process, done)
			return fmt.Errorf("server startup: %w (check %s)", ctx.Err(), logPath)
		case <-ticker.C:
		}
	}
}

// stopChild ends a child of this command that failed to start: SIGTERM so it
// can release its listener and tailscale handler, then SIGKILL after the grace
// period. done receives once the child has been reaped.
func stopChild(process *os.Process, done <-chan error) {
	if process.Signal(syscall.SIGTERM) == nil {
		select {
		case <-done:
			return
		case <-time.After(webGrace):
		}
	}
	_ = process.Kill()
	<-done
}

// processHandle holds one process. A signal through it never reaches another
// process that later takes the same PID.
type processHandle interface {
	Signal(syscall.Signal) error
	// Wait reports whether the process exited within the duration.
	Wait(time.Duration) bool
	Close() error
}

var (
	// errProcessGone is a process that has already exited.
	errProcessGone = errors.New("the process has exited")
	// errNoProcessHandle is a platform or kernel without PID-bound handles.
	errNoProcessHandle = errors.New("no process handle on this system")
)

// openProcess holds the process with a PID. Tests replace it.
var openProcess = openPidfd

// killGrace is how long a killed gateway may take to exit.
const killGrace = 5 * time.Second

// stopResult is what stopping a gateway established.
type stopResult int

const (
	// stopRefused signalled nothing: the process did not prove it is the
	// gateway, or the stop could not begin.
	stopRefused stopResult = iota
	// stopExited is a gateway that exited on request, or had already exited.
	stopExited
	// stopForced is a gateway killed after the grace period whose exit was
	// confirmed.
	stopForced
	// stopUncertain is a gateway that was asked to stop but whose exit was not
	// established. It may still serve.
	stopUncertain
)

// exited reports whether the gateway is known to have exited.
func (r stopResult) exited() bool { return r == stopExited || r == stopForced }

// errUnprovenGateway is a recorded process that did not prove it is this
// home's gateway, so this command signals nothing.
var errUnprovenGateway = errors.New("albedo web cannot prove that the process in web.json is its gateway, so it was not stopped; stop it from its terminal or service manager")

// recordedServer is a server this command found by its record rather than
// started: the web gateway (web.json) or the proxy (proxy.json). It may be
// signalled only after it proves it wrote the record.
type recordedServer struct {
	// name is the command that runs it, for messages.
	name string
	// owned reports whether the recorded process proves it is this server.
	owned func(webui.Manifest) bool
	// unproven is the refusal when it does not.
	unproven error
}

// webGateway is the gateway recorded in web.json.
var webGateway = recordedServer{name: "albedo web", owned: func(m webui.Manifest) bool { return gatewayOwned(m) }, unproven: errUnprovenGateway}

// stopGateway is the one way the web commands stop a recorded gateway
// (recordedServer.stop).
func stopGateway(manifest webui.Manifest) (stopResult, error) {
	return webGateway.stop(manifest)
}

// stop is the one way a command stops a recorded server. It holds the process
// before it checks the server's proof and signals only through that hold, so
// a process that takes the PID after the proof, during the grace period, or
// before the kill gets no signal. Where no such hold exists (outside Linux),
// it asks the proven server to stop itself and does not escalate.
func (s recordedServer) stop(manifest webui.Manifest) (stopResult, error) {
	handle, err := openProcess(manifest.PID)
	switch {
	case errors.Is(err, errProcessGone):
		return stopExited, nil
	case errors.Is(err, errNoProcessHandle):
		return s.requestStop(manifest)
	case err != nil:
		return stopRefused, err
	}
	defer handle.Close()
	if !s.owned(manifest) {
		return stopRefused, s.unproven
	}
	switch err := handle.Signal(syscall.SIGTERM); {
	case errors.Is(err, errProcessGone):
		return stopExited, nil
	case err != nil:
		return stopRefused, err
	}
	if handle.Wait(webGrace) {
		return stopExited, nil
	}
	if err := handle.Signal(syscall.SIGKILL); err != nil && !errors.Is(err, errProcessGone) {
		return stopUncertain, fmt.Errorf("%s (pid %d) did not stop, and it could not be killed: %w", s.name, manifest.PID, err)
	}
	if handle.Wait(killGrace) {
		return stopForced, fmt.Errorf("%s (pid %d) did not stop in time, so it was killed", s.name, manifest.PID)
	}
	return stopUncertain, fmt.Errorf("%s (pid %d) did not exit after it was killed", s.name, manifest.PID)
}

// requestStop asks a proven server to stop itself and waits for its process
// to exit. It watches for the exit before it sends the request, so an exit
// right after the request is not missed. A server that has not exited by the
// deadline is reported as uncertain rather than killed.
func (s recordedServer) requestStop(manifest webui.Manifest) (stopResult, error) {
	watch, err := watchExit(manifest.PID)
	switch {
	case errors.Is(err, errProcessGone):
		return stopExited, nil
	case err != nil:
		watch = nil
	default:
		defer watch.Close()
	}
	switch err := webui.RequestStop(manifest); {
	case errors.Is(err, webui.ErrUnproven), errors.Is(err, webui.ErrStopUnsupported):
		return stopRefused, s.unproven
	case errors.Is(err, webui.ErrStopUnanswered):
		// The request may have reached the server, which may be stopping:
		// its exit decides.
	case err != nil:
		return stopRefused, err
	}
	if watch == nil {
		watch = pidPoll(manifest.PID)
	}
	if watch.Wait(webGrace) {
		return stopExited, nil
	}
	return stopUncertain, fmt.Errorf("%s (pid %d) did not exit after it was asked to stop; stop it from its terminal or service manager", s.name, manifest.PID)
}

// exitWatch reports when one process exits.
type exitWatch interface {
	// Wait reports whether the process exited within the duration.
	Wait(time.Duration) bool
	Close() error
}

// pidPoll waits for a PID to disappear, where the system offers no exit
// event. A zombie or a process that took the PID keeps it, so such a wait
// ends at its deadline and the exit stays unestablished.
type pidPoll int

func (p pidPoll) Wait(d time.Duration) bool {
	until := time.Now().Add(d)
	for !errors.Is(syscall.Kill(int(p), 0), syscall.ESRCH) {
		if time.Now().After(until) {
			return false
		}
		time.Sleep(25 * time.Millisecond)
	}
	return true
}

func (pidPoll) Close() error { return nil }
