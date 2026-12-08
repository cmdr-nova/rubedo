//go:build linux

// The fake user manager and fake daemons that the service reconciler model
// (daemon_service_model_test.go) drives. The fake keeps the state that
// systemd keeps for a user unit: the unit file on disk, the definition loaded
// at the last daemon-reload, enablement, the main process and its invocation,
// and a failed result. A fault fails the nth call of one verb before or after
// its effect, or cancels the caller once the effect is submitted.
package entrypoint

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testwire"
)

type faultMode int

const (
	faultBefore faultMode = iota // fail without the effect
	faultAfter                   // apply the effect, then fail the reply
	faultCancel                  // apply the effect, then cancel the caller
)

func (mode faultMode) String() string {
	return [...]string{"before", "after", "cancel"}[mode]
}

type fault struct {
	// alongside, when set, changes the world outside the CLI at the moment
	// the fault fires, with the manager lock held.
	alongside func()
	verb      string
	nth       int
	mode      faultMode
}

func (f fault) String() string { return fmt.Sprintf("%s#%d/%s", f.verb, f.nth, f.mode) }

// unitState is what the manager holds for one unit name.
type unitState struct {
	main    *fakeDaemon
	wrapper *exec.Cmd // a non-exec launcher's process, which is the main pid instead
	// override replaces observed properties, as a drop-in or a stale
	// loaded definition would.
	override   map[string]string
	invocation string
	loaded     []byte // definition read at the last daemon-reload; nil when not loaded
	// transition answers this many more observations as a start in progress.
	transition int
	enabled    bool
	failed     bool
	// hideReload reports NeedDaemonReload=no for a loaded definition that
	// differs from the file, as systemd does when the file's change escapes
	// its timestamp check.
	hideReload bool
}

type fakeManager struct {
	procCtx    context.Context
	checker    *testwire.Checker
	names      map[string]string // unit name -> file path
	units      map[string]*unitState
	counts     map[string]int
	fault      *fault
	cancel     context.CancelFunc
	home       string
	wrapperExe string        // ALBEDO_DAEMON value whose units start through a non-exec wrapper
	daemons    []*fakeDaemon // every daemon started for the home
	wrappers   []*exec.Cmd   // every non-exec launcher process
	calls      [][]string
	violations []string
	mu         sync.Mutex
	nextID     int
	fired      bool
	down       bool // every call fails, as with an unreachable user manager
}

func newFakeManager(ctx context.Context, checker *testwire.Checker, home string, names map[string]string, wrapper string) *fakeManager {
	return &fakeManager{procCtx: ctx, checker: checker, home: home, names: names, units: map[string]*unitState{}, counts: map[string]int{}, wrapperExe: wrapper}
}

func (m *fakeManager) unit(name string) *unitState {
	if m.units[name] == nil {
		m.units[name] = &unitState{}
	}
	return m.units[name]
}

func (m *fakeManager) violate(format string, args ...any) {
	m.violations = append(m.violations, fmt.Sprintf(format, args...))
}

// report records a violation a fake daemon observed.
func (m *fakeManager) report(format string, args ...any) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.violate(format, args...)
}

// run answers one systemctl --user call.
func (m *fakeManager) run(ctx context.Context, args ...string) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.calls = append(m.calls, slices.Clone(args))
	if m.down {
		return "Failed to connect to bus: No medium found", errors.New("exit status 1")
	}
	verb := args[0]
	m.counts[verb]++
	var armed *fault
	if f := m.fault; f != nil && !m.fired && f.verb == verb && f.nth == m.counts[verb] {
		armed = f
		m.fired = true
	}
	if armed != nil && armed.mode == faultBefore {
		if armed.alongside != nil {
			armed.alongside()
		}
		return "injected failure", errors.New("exit status 1")
	}
	output, err := m.apply(args)
	if err != nil {
		return output, err
	}
	if armed != nil {
		if armed.alongside != nil {
			armed.alongside()
		}
		if armed.mode == faultCancel && m.cancel != nil {
			m.cancel()
			<-ctx.Done()
			return "", ctx.Err()
		}
		return "reply lost", errors.New("exit status 1")
	}
	return output, nil
}

func (m *fakeManager) apply(args []string) (string, error) {
	verb, name := args[0], ""
	if len(args) > 1 {
		name = args[1]
	}
	switch verb {
	case "show":
		return m.show(name), nil
	case "daemon-reload":
		for unitName, path := range m.names {
			//nolint:gosec // G304: reads fake service unit file inside t.TempDir()
			data, err := os.ReadFile(path)
			if err != nil {
				m.unit(unitName).loaded = nil
				continue
			}
			m.unit(unitName).loaded = data
			m.unit(unitName).override, m.unit(unitName).hideReload = nil, false
		}
		return "", nil
	case "enable", "disable":
		if _, known := m.names[name]; !known {
			return "Unit file " + name + " does not exist.", errors.New("exit status 1")
		}
		m.unit(name).enabled = verb == "enable"
		return "", nil
	case "reset-failed":
		m.unit(name).failed = false
		return "", nil
	case "start":
		unit := m.unit(name)
		if unit.loaded == nil {
			return "Unit " + name + " not found.", errors.New("exit status 5")
		}
		if unit.main.isAlive() {
			return "", nil
		}
		return "", m.startMain(unit)
	case "stop":
		// The reconciler stops daemons over HTTP by instance; a name-addressed
		// stop could end a replacement it never observed.
		m.violate("name-addressed stop of %s", name)
		if unit := m.unit(name); unit.main.isAlive() {
			unit.main.exit(false)
		}
		return "", nil
	}
	return "unknown verb " + verb, errors.New("exit status 1")
}

// startMain runs the loaded definition: a daemon for its home whose pid is
// the main pid, or, for a non-exec launcher, a wrapper whose own pid is.
func (m *fakeManager) startMain(unit *unitState) error {
	_, environment, ok := parseUnitCommand(unit.loaded)
	if !ok {
		return errors.New("unparseable loaded unit")
	}
	unit.failed = false
	m.nextID++
	unit.invocation = fmt.Sprintf("invocation-%d", m.nextID)
	started, err := m.startDaemon()
	if err != nil {
		return err
	}
	unit.main = started
	unit.wrapper = nil
	if slices.Contains(environment, "ALBEDO_DAEMON="+m.wrapperExe) {
		wrapper, err := startProcess(m.procCtx)
		if err != nil {
			return err
		}
		go func() { _ = wrapper.Wait() }()
		m.wrappers = append(m.wrappers, wrapper)
		unit.wrapper = wrapper
	}
	return nil
}

// startProcess starts a stand-in process whose pid a fake reports. It ends
// with the test binary, and on its own after five minutes, so a killed test
// leaves nothing behind.
func startProcess(ctx context.Context) (*exec.Cmd, error) {
	process := exec.CommandContext(ctx, "sleep", "300")
	process.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
	return process, process.Start()
}

// startDaemon starts a daemon for the home that publishes its record.
func (m *fakeManager) startDaemon() (*fakeDaemon, error) {
	m.nextID++
	started, err := startFakeDaemon(m.procCtx, m.checker, m.home, fmt.Sprintf("instance-%d", m.nextID), m)
	if err != nil {
		return nil, err
	}
	m.daemons = append(m.daemons, started)
	return started, nil
}

func (m *fakeManager) show(name string) string {
	path, known := m.names[name]
	unit := m.unit(name)
	values := map[string]string{"LoadState": "not-found", "ActiveState": "inactive", "SubState": "dead", "MainPID": "0", "Job": "", "FragmentPath": "", "UnitFileState": "disabled", "InvocationID": "", "NeedDaemonReload": "no", "Result": "success", "NRestarts": "0", "ExecMainStatus": "0"}
	if !known || unit.loaded == nil {
		maps.Copy(values, unit.override)
		return formatProperties(values)
	}
	values["LoadState"], values["FragmentPath"] = "loaded", path
	if unit.enabled {
		values["UnitFileState"] = "enabled"
	}
	//nolint:gosec // G304: reads fake service unit file inside t.TempDir()
	if current, err := os.ReadFile(path); err == nil && string(current) != string(unit.loaded) && !unit.hideReload {
		values["NeedDaemonReload"] = "yes"
	}
	switch {
	case unit.main.isAlive():
		pid := unit.main.pid()
		if unit.wrapper != nil {
			pid = unit.wrapper.Process.Pid
		}
		values["ActiveState"], values["SubState"], values["MainPID"], values["InvocationID"] = "active", "running", strconv.Itoa(pid), unit.invocation
	case unit.failed:
		values["ActiveState"], values["SubState"], values["Result"], values["ExecMainStatus"] = "failed", "failed", "signal", "9"
	}
	if unit.transition > 0 {
		unit.transition--
		values["ActiveState"], values["SubState"], values["Job"] = "activating", "start", "1 start running"
	}
	executable, environment, _ := parseUnitCommand(unit.loaded)
	quoted := make([]string, len(environment))
	for index, entry := range environment {
		quoted[index] = strconv.Quote(entry)
	}
	maps.Copy(values, map[string]string{
		"ExitType": "main", "RemainAfterExit": "no", "DropInPaths": "", "TriggeredBy": "",
		"ExecCondition": "", "ExecStartPre": "", "ExecStartPost": "", "ExecStop": "", "ExecStopPost": "",
		"EnvironmentFiles": "", "RestartForceExitStatus": "", "KillSignal": "15", "SendSIGHUP": "no", "SendSIGKILL": "yes",
		"FinalKillSignal": "9", "TimeoutStopFailureMode": "terminate",
		"ExecStart":   "{ path=" + executable + " ; argv[]=" + executable + " daemon --serve ; ignore_errors=no ; }",
		"Environment": strings.Join(quoted, " "),
	})
	maps.Copy(values, loadedSettings(unit.loaded))
	maps.Copy(values, unit.override)
	return formatProperties(values)
}

// loadedSettings reports the lifecycle settings of a unit as systemctl show
// does, with systemd's defaults for the settings the file leaves out.
func loadedSettings(data []byte) map[string]string {
	values := map[string]string{
		"Type": "simple", "KillMode": "control-group", "Restart": "no", "RestartPreventExitStatus": "",
		"RestartUSec": "100ms", "TimeoutStopUSec": "1min 30s", "StartLimitIntervalUSec": "10s", "StartLimitBurst": "5",
		"StandardOutput": "journal", "StandardError": "inherit",
	}
	seconds := func(value string) string {
		if value == "60" {
			return "1min"
		}
		return value + "s"
	}
	for line := range strings.SplitSeq(string(data), "\n") {
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		switch key {
		case "Type", "KillMode", "Restart", "RestartPreventExitStatus", "StartLimitBurst":
			values[key] = value
		case "RestartSec":
			values["RestartUSec"] = seconds(value)
		case "TimeoutStopSec":
			values["TimeoutStopUSec"] = seconds(value)
		case "StartLimitIntervalSec":
			values["StartLimitIntervalUSec"] = seconds(value)
		case "StandardOutput", "StandardError":
			values[key], _, _ = strings.Cut(value, ":")
		}
	}
	return values
}

func formatProperties(values map[string]string) string {
	var out strings.Builder
	for key, value := range values {
		fmt.Fprintf(&out, "%s=%s\n", key, value)
	}
	return out.String()
}

// parseUnitCommand reads the executable and environment of a unit in the
// generated or home-manager shape, independently of the renderer.
func parseUnitCommand(data []byte) (string, []string, bool) {
	var executable string
	var environment []string
	found := false
	for line := range strings.SplitSeq(string(data), "\n") {
		if value, ok := strings.CutPrefix(line, "ExecStart=:"); ok {
			value, ok = strings.CutSuffix(value, " daemon --serve")
			unquoted, err := strconv.Unquote(value)
			if !ok || err != nil {
				return "", nil, false
			}
			executable, found = strings.ReplaceAll(unquoted, "%%", "%"), true
		}
		if value, ok := strings.CutPrefix(line, "Environment="); ok {
			unquoted, err := strconv.Unquote(value)
			if err != nil {
				return "", nil, false
			}
			environment = append(environment, strings.ReplaceAll(unquoted, "%%", "%"))
		}
	}
	return executable, environment, found
}

// crash ends the main process without a shutdown. With restart the manager
// starts a replacement at once; otherwise the unit is left failed.
func (m *fakeManager) crash(name string, restart bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	unit := m.unit(name)
	if !unit.main.isAlive() {
		return
	}
	unit.main.exit(true)
	if restart {
		if err := m.startMain(unit); err != nil {
			m.violate("restart after crash: %v", err)
		}
		return
	}
	unit.failed = true
}

// replace starts a new main process for the unit whose main process is
// draining, as a manager restarting it or another client starting it would.
func (m *fakeManager) replace(draining *fakeDaemon) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, unit := range m.units {
		if unit.main == draining {
			if err := m.startMain(unit); err != nil {
				m.violate("replacement: %v", err)
			}
		}
	}
}

func (m *fakeManager) live() []*fakeDaemon {
	var alive []*fakeDaemon
	for _, d := range m.daemons {
		if d.isAlive() {
			alive = append(alive, d)
		}
	}
	return alive
}

func (m *fakeManager) close() {
	for _, d := range m.daemons {
		d.exit(true)
	}
	for _, wrapper := range m.wrappers {
		_ = wrapper.Process.Kill()
	}
}

// daemonOwner is the fake service manager a fake daemon reports to.
type daemonOwner interface {
	// report records a contract violation.
	report(format string, args ...any)
	// replace starts a replacement for a draining daemon.
	replace(draining *fakeDaemon)
}

// fakeDaemon answers the daemon's identity and shutdown operations, checked
// against the OpenAPI contract, from a real process id that ends with it.
type fakeDaemon struct {
	owner   daemonOwner
	server  *httptest.Server
	process *exec.Cmd
	exited  chan struct{}
	// dieAtShutdown, when set, makes the daemon die as a shutdown request
	// reaches it, before any reply: it drops the connection and runs the
	// hook, which ends it.
	dieAtShutdown func()
	home          string
	instance      string
	token         string
	mu            sync.Mutex
	// shutdowns counts accepted shutdown requests.
	shutdowns int
	// lostShutdowns counts shutdown requests that reached it as it died.
	lostShutdowns int
	alive         bool
	draining      bool
	// replaceOnDrain has the manager start a replacement main process as
	// this one drains, before it exits.
	replaceOnDrain bool
}

func startFakeDaemon(ctx context.Context, checker *testwire.Checker, home, instance string, owner daemonOwner) (*fakeDaemon, error) {
	process, err := startProcess(ctx)
	if err != nil {
		return nil, err
	}
	d := &fakeDaemon{process: process, exited: make(chan struct{}), owner: owner, home: home, instance: instance, token: "token-" + instance, alive: true}
	go func() {
		_ = process.Wait()
		close(d.exited)
	}()
	d.server = httptest.NewServer(checker.Handler(http.HandlerFunc(d.serve)))
	record, err := json.Marshal(daemon.ConnectionSnapshot{InstanceID: instance, Token: d.token, Build: "fake-build", Port: d.server.Listener.Addr().(*net.TCPAddr).Port, Pid: d.pid(), Version: daemon.ProtocolVersion})
	if err == nil {
		err = os.WriteFile(filepath.Join(home, "daemon.json"), record, 0o600)
	}
	if err != nil {
		d.exit(true)
		return nil, err
	}
	return d, nil
}

func (d *fakeDaemon) pid() int { return d.process.Process.Pid }

func (d *fakeDaemon) isAlive() bool {
	if d == nil {
		return false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.alive
}

func (d *fakeDaemon) serve(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("Authorization") != "Bearer "+d.token {
		testwire.WriteProblem(w, http.StatusUnauthorized, "authentication_required", "bad token")
		return
	}
	d.mu.Lock()
	state := "ready"
	if d.draining {
		state = "draining"
	}
	d.mu.Unlock()
	switch r.Method + " " + r.URL.Path {
	case "GET /server":
		w.Header().Set("Content-Type", "application/json")
		if err := json.NewEncoder(w).Encode(map[string]any{
			"instance_id": d.instance, "pid": d.pid(), "protocol": daemon.ProtocolVersion, "state": state,
			"capabilities": map[string]int{"durable_inputs": 1, "session_replay": 2, "collection_invalidation": 1, "tool_progress": 1},
			"build":        "fake-build", "digest": nil, "extensions": []any{}, "quota": nil, "notices": []any{},
		}); err != nil {
			d.owner.report("encode server response: %v", err)
		}
	case "POST /server/shutdown":
		var request struct {
			InstanceID string `json:"instance_id"`
		}
		_ = json.NewDecoder(r.Body).Decode(&request)
		if request.InstanceID != d.instance {
			d.owner.report("shutdown for %s reached %s", request.InstanceID, d.instance)
			testwire.WriteProblem(w, http.StatusConflict, "instance_mismatch", "another daemon")
			return
		}
		d.mu.Lock()
		if die := d.dieAtShutdown; die != nil {
			d.dieAtShutdown = nil
			d.lostShutdowns++
			d.mu.Unlock()
			// A hijacked connection no longer holds up the server's Close.
			conn, _, err := http.NewResponseController(w).Hijack()
			die()
			if err == nil {
				_ = conn.Close()
			}
			return
		}
		d.draining = true
		d.shutdowns++
		replace := d.replaceOnDrain
		d.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusAccepted)
		if err := json.NewEncoder(w).Encode(map[string]string{"instance_id": d.instance, "state": "draining"}); err != nil {
			d.owner.report("encode shutdown response: %v", err)
		}
		go func() {
			if replace {
				d.owner.replace(d)
			}
			d.exit(false)
		}()
	default:
		testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
	}
}

// exit ends the daemon. A clean exit removes its record, as the daemon does
// after draining; a crash leaves the record behind.
func (d *fakeDaemon) exit(crash bool) {
	d.mu.Lock()
	if !d.alive {
		d.mu.Unlock()
		return
	}
	d.alive = false
	d.mu.Unlock()
	if !crash {
		path := filepath.Join(d.home, "daemon.json")
		var record daemon.ConnectionSnapshot
		//nolint:gosec // G304: reads fake daemon.json inside t.TempDir()
		if data, err := os.ReadFile(path); err == nil && json.Unmarshal(data, &record) == nil && record.InstanceID == d.instance {
			_ = os.Remove(path)
		}
	}
	if crash {
		d.server.CloseClientConnections()
	}
	// Close waits for the shutdown reply to finish, as a draining daemon does.
	d.server.Close()
	_ = d.process.Process.Kill()
	<-d.exited
}
