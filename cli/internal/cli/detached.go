package cli

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"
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
