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
			_ = stopDetached(child.Process.Pid)
			<-done
			return fmt.Errorf("server startup: %w (check %s)", ctx.Err(), logPath)
		case <-ticker.C:
		}
	}
}

// stopDetached gives the server time to release its listener and tailscale handler.
func stopDetached(pid int) error {
	if err := syscall.Kill(pid, syscall.SIGTERM); err != nil {
		return err
	}
	until := time.Now().Add(webGrace)
	for syscall.Kill(pid, 0) == nil {
		if time.Now().After(until) {
			_ = syscall.Kill(pid, syscall.SIGKILL)
			return fmt.Errorf("server %d did not stop, so it was killed", pid)
		}
		time.Sleep(25 * time.Millisecond)
	}
	return nil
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

// stopGateway is the one way the web commands stop a recorded gateway. It
// holds the process before it checks the gateway's proof and signals only
// through that hold, so a process that takes the PID after the proof, during
// the grace period, or before the kill gets no signal. Where no such hold
// exists (outside Linux), it asks the proven gateway to stop itself and does
// not escalate.
func stopGateway(manifest webui.Manifest) (stopResult, error) {
	handle, err := openProcess(manifest.PID)
	switch {
	case errors.Is(err, errProcessGone):
		return stopExited, nil
	case errors.Is(err, errNoProcessHandle):
		return requestGatewayStop(manifest)
	case err != nil:
		return stopRefused, err
	}
	defer handle.Close()
	if !gatewayOwned(manifest) {
		return stopRefused, errUnprovenGateway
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
		return stopUncertain, fmt.Errorf("albedo web (pid %d) did not stop, and it could not be killed: %w", manifest.PID, err)
	}
	if handle.Wait(killGrace) {
		return stopForced, fmt.Errorf("albedo web (pid %d) did not stop in time, so it was killed", manifest.PID)
	}
	return stopUncertain, fmt.Errorf("albedo web (pid %d) did not exit after it was killed", manifest.PID)
}

// requestGatewayStop asks a proven gateway to stop itself and waits for its
// process to exit. A wait for a PID cannot tell the gateway from a process
// that took its PID, so a gateway that has not exited by the deadline is
// reported as uncertain rather than killed.
func requestGatewayStop(manifest webui.Manifest) (stopResult, error) {
	switch err := webui.RequestStop(manifest); {
	case errors.Is(err, webui.ErrUnproven), errors.Is(err, webui.ErrStopUnsupported):
		return stopRefused, errUnprovenGateway
	case err != nil:
		return stopRefused, err
	}
	until := time.Now().Add(webGrace)
	for !errors.Is(syscall.Kill(manifest.PID, 0), syscall.ESRCH) {
		if time.Now().After(until) {
			return stopUncertain, fmt.Errorf("albedo web (pid %d) did not exit after it was asked to stop; stop it from its terminal or service manager", manifest.PID)
		}
		time.Sleep(25 * time.Millisecond)
	}
	return stopExited, nil
}
