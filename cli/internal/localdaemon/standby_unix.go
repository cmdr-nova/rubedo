//go:build unix

package localdaemon

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// A standby answers within this long or the launch goes cold.
const standbySilence = 50 * time.Millisecond

// standbyBase is the per-user directory standbys advertise in, created 0700,
// or "" when standbys are off or the directory is not this user's alone. The
// mode is the access check: only this user (or root) can reach a socket in it.
func standbyBase() string {
	if os.Getenv("ALBEDO_STANDBY") == "0" {
		return ""
	}
	base := os.Getenv("ALBEDO_STANDBY_DIR")
	if base == "" {
		if runtime := os.Getenv("XDG_RUNTIME_DIR"); runtime != "" {
			base = filepath.Join(runtime, "albedo-standby")
		} else {
			base = filepath.Join(os.TempDir(), "albedo-standby-"+strconv.Itoa(os.Getuid()))
		}
	}
	//nolint:gosec // G703: creates per-user standby directory configured via env/runtime dir
	if err := os.Mkdir(base, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return ""
	}
	//nolint:gosec // G703: validates ownership and mode of per-user standby directory
	info, err := os.Lstat(base)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0o077 != 0 {
		return ""
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); !ok || int(stat.Uid) != os.Getuid() {
		return ""
	}
	return base
}

// runtimeDigest is the build seal of the application a daemon executable runs:
// a packaged wrapper's <package>/lib/albedo/albedo, a test snapshot's
// <dir>/albedo, or the app around <app>/priv/bin. Unsealed builds have none.
func runtimeDigest(options LocalOptions) string {
	executable, err := RuntimeExecutable(options.ProjectRoot)
	if err != nil {
		return ""
	}
	resolved, err := filepath.EvalSymlinks(executable)
	if err != nil {
		return ""
	}
	dir := filepath.Dir(resolved)
	for _, app := range []string{filepath.Join(dir, "..", "lib", "albedo", "albedo"), filepath.Join(dir, "albedo"), filepath.Dir(filepath.Dir(dir))} {
		//nolint:gosec // G304: reads sealed build digest sidecar in resolved application directory
		data, err := os.ReadFile(filepath.Join(app, ".build-digest-v2"))
		if err == nil && len(data) == 65 && data[64] == '\n' && strings.Trim(string(data[:64]), "0123456789abcdef") == "" {
			return string(data[:64])
		}
	}
	return ""
}

type standbyRecord struct {
	Pid    int    `json:"pid"`
	Digest string `json:"digest"`
	Socket string `json:"socket"`
}

// liveStandby reads the record a standby of this build wrote and reports
// whether its process still runs.
func liveStandby(base, digest string) (standbyRecord, bool) {
	var record standbyRecord
	//nolint:gosec // G304: reads standby record inside validated per-user standby directory
	data, err := os.ReadFile(filepath.Join(base, digest[:16]+".json"))
	if err != nil || json.Unmarshal(data, &record) != nil || record.Digest != digest || record.Pid <= 0 {
		return record, false
	}
	err = syscall.Kill(record.Pid, 0)
	return record, err == nil || errors.Is(err, syscall.EPERM)
}

func environment(entries []string) map[string]string {
	values := make(map[string]string, len(entries))
	for _, entry := range entries {
		if key, value, ok := strings.Cut(entry, "="); ok {
			values[key] = value
		}
	}
	return values
}

// handOver gives the home this command would boot to a standby of the same
// build: the environment, working directory and log descriptor the command
// would have started with. It reports false, and nothing has started, when no
// standby answers in time or one refuses. A taken handover reports the
// daemon's exit on the returned channel.
func handOver(ctx context.Context, options LocalOptions, cmd *exec.Cmd, log *os.File) (*net.UnixConn, <-chan error, bool) {
	digest := runtimeDigest(options)
	if digest == "" {
		return nil, nil, false
	}
	base := standbyBase()
	if base == "" {
		return nil, nil, false
	}
	record, alive := liveStandby(base, digest)
	if !alive {
		return nil, nil, false
	}
	dialer := net.Dialer{Timeout: standbySilence}
	dialed, err := dialer.DialContext(ctx, "unix", record.Socket)
	if err != nil {
		return nil, nil, false
	}
	conn, ok := dialed.(*net.UnixConn)
	if !ok {
		_ = dialed.Close()
		return nil, nil, false
	}
	if !offer(conn, cmd, digest, log) {
		_ = conn.Close()
		return nil, nil, false
	}
	exited := make(chan error, 1)
	go func() {
		output, _ := io.ReadAll(io.LimitReader(conn, 64))
		status := -1
		if code, ok := strings.CutPrefix(strings.TrimSpace(string(output)), "exit "); ok {
			if parsed, err := strconv.Atoi(code); err == nil {
				status = parsed
			}
		}
		exited <- &standbyExitError{status: status}
	}()
	return conn, exited, true
}

func offer(conn *net.UnixConn, cmd *exec.Cmd, digest string, log *os.File) bool {
	cwd := cmd.Dir
	if cwd == "" {
		var err error
		if cwd, err = os.Getwd(); err != nil {
			return false
		}
	}
	var limit syscall.Rlimit
	if syscall.Getrlimit(syscall.RLIMIT_NOFILE, &limit) != nil {
		return false
	}
	request, err := json.Marshal(map[string]any{
		"digest": digest, "max_fds": limit.Cur, "cwd": cwd, "env": environment(cmd.Env),
	})
	if err != nil {
		return false
	}
	if len(request) > math.MaxUint32 {
		return false
	}
	//nolint:gosec // G115: len(request) is non-negative and checked against math.MaxUint32 above
	message := binary.BigEndian.AppendUint32(nil, uint32(len(request)))
	message = append(message, request...)
	if conn.SetDeadline(time.Now().Add(standbySilence)) != nil {
		return false
	}
	// A stream socket may take only part of the message with the descriptor.
	sent, _, err := conn.WriteMsgUnix(message, syscall.UnixRights(int(log.Fd())), nil)
	if err != nil {
		return false
	}
	if _, err := conn.Write(message[sent:]); err != nil {
		return false
	}
	answer := make([]byte, 0, 128)
	buffer := make([]byte, 128)
	for !bytes.Contains(answer, []byte("\n")) && len(answer) < 4096 {
		n, err := conn.Read(buffer)
		if err != nil {
			return false
		}
		answer = append(answer, buffer[:n]...)
	}
	if string(answer) != "ok\n" {
		return false
	}
	if _, err := conn.Write([]byte("go\n")); err != nil {
		return false
	}
	return conn.SetDeadline(time.Time{}) == nil
}

// startStandby starts one detached standby for this build unless one runs.
// Its stdout and stderr are a pipe it reads itself (fd 3) and relays to the
// log of whichever daemon it becomes.
func startStandby(ctx context.Context, options LocalOptions) {
	cmd, err := LocalCommand(context.WithoutCancel(ctx), options)
	if err != nil {
		return
	}
	digest := runtimeDigest(options)
	if digest == "" {
		return
	}
	base := standbyBase()
	// Its socket, <base>/<16 hex>-<pid>.sock, must fit a sockaddr_un.
	if base == "" || len(base)+30 > 103 {
		return
	}
	if _, alive := liveStandby(base, digest); alive {
		return
	}
	env := make([]string, 0, len(cmd.Env)+2)
	for _, entry := range cmd.Env {
		if !strings.HasPrefix(entry, "ALBEDO_HOME=") {
			env = append(env, entry)
		}
	}
	launched, err := json.Marshal(environment(env))
	if err != nil {
		return
	}
	env = append(env, "ALBEDO_STANDBY_SERVE="+base, "ALBEDO_STANDBY_ENV="+string(launched))
	cmd.Env = env
	read, write, err := os.Pipe()
	if err != nil {
		return
	}
	defer func() { _ = read.Close() }()
	defer func() { _ = write.Close() }()
	cmd.Stdout, cmd.Stderr, cmd.ExtraFiles = write, write, []*os.File{read}
	detach(cmd)
	passFileLimit()
	if cmd.Start() == nil {
		go func() { _ = cmd.Wait() }()
	}
}
