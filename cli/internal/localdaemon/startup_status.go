package localdaemon

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/charmbracelet/x/ansi"
)

// StartupStatus is what a starting daemon's log says it is doing.
type StartupStatus struct {
	// Compiling is the Gleam package being compiled, and Compiled how many
	// packages the log has named so far; Gleam prints no total.
	Compiling string
	// Phase is the daemon's own startup phase in plain words, or the
	// launcher's while it stops the daemon it replaces.
	Phase    string
	Compiled int
}

type startupStatusKey struct{}

// WithStartupStatus has the launches under ctx call report whenever what the
// daemon they wait for says it is doing changes.
func WithStartupStatus(ctx context.Context, report func(StartupStatus)) context.Context {
	return context.WithValue(ctx, startupStatusKey{}, report)
}

// reportStartup tells the caller of ctx, if it asked, what startup is doing.
func reportStartup(ctx context.Context, status StartupStatus) {
	if report, ok := ctx.Value(startupStatusKey{}).(func(StartupStatus)); ok {
		report(status)
	}
}

// startupPhases are the daemon's `startup:` lines in plain words.
var startupPhases = map[string]string{
	"opening storage and installing extensions": "opening storage",
	"preparing core storage":                    "preparing storage",
	"starting services":                         "starting services",
}

// statusReadLimit bounds how much of the log one check reads; the rest waits
// for the next.
const statusReadLimit = 256 << 10

// statusFollower reads the lines a starting daemon adds to its log into a
// StartupStatus.
type statusFollower struct {
	ctx     context.Context
	partial []byte
	status  StartupStatus
	offset  int64
}

// rewind reads the log from offset on, as after a rotation.
func (f *statusFollower) rewind(offset int64) { f.offset, f.partial = offset, nil }

// follow reads the log from where it stopped, if it has grown past that to
// size, and reports a changed status.
func (f *statusFollower) follow(logPath string, size int64) {
	if f.offset >= size {
		return
	}
	file, err := os.OpenInRoot(filepath.Dir(logPath), filepath.Base(logPath))
	if err != nil {
		return
	}
	defer func() { _ = file.Close() }()
	if _, err = file.Seek(f.offset, io.SeekStart); err != nil {
		return
	}
	data, _ := io.ReadAll(io.LimitReader(file, statusReadLimit))
	f.offset += int64(len(data))
	data = append(f.partial, data...)
	end := bytes.LastIndexByte(data, '\n')
	f.partial = bytes.Clone(data[end+1:])
	before := f.status
	for line := range strings.SplitSeq(string(data[:end+1]), "\n") {
		f.status = nextStatus(f.status, line)
	}
	if f.status != before {
		reportStartup(f.ctx, f.status)
	}
}

// nextStatus is status after the log line: Gleam naming a package it
// compiles, or the daemon naming a startup phase.
func nextStatus(status StartupStatus, line string) StartupStatus {
	line = strings.TrimSpace(ansi.Strip(line))
	if name, ok := strings.CutPrefix(line, "Compiling "); ok && name != "" && !strings.Contains(name, " ") {
		status.Compiling, status.Compiled, status.Phase = name, status.Compiled+1, ""
	} else if phase, ok := strings.CutPrefix(line, "startup: "); ok {
		status.Phase = phase
		if plain, known := startupPhases[phase]; known {
			status.Phase = plain
		}
	}
	return status
}
