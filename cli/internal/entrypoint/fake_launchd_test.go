//go:build linux

// The fake launchd that the launchd reconciler model
// (daemon_service_launchd_model_test.go) drives through
// loginservice.UseLaunchctl. It keeps what launchd keeps for a LaunchAgent in
// the GUI domain: the plist bootstrapped under each label and the path it came
// from, the disabled overrides, the job's process, run count and last exit,
// and a scheduled relaunch after a failed exit (KeepAlive with
// SuccessfulExit=false). print renders the captured native output in
// loginservice/testdata/launchd, so the production parser reads what macOS
// prints. A fault fails the nth call of one verb before or after its effect,
// cancels the caller once the effect is submitted, or lets the call succeed
// and changes the world outside the CLI just before it answers.
package entrypoint

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"

	"albedo/cli/internal/testutil/testwire"
)

// launchctlExitError is a nonzero launchctl exit status.
type launchctlExitError int

func (e launchctlExitError) Error() string { return fmt.Sprintf("exit status %d", int(e)) }
func (e launchctlExitError) ExitCode() int { return int(e) }

const (
	launchdFaultBefore = iota // fail without the effect
	launchdFaultAfter         // apply the effect, then fail the reply
	launchdFaultCancel        // apply the effect, then cancel the caller
	launchdFaultQuiet         // only alongside acts, before the call answers
)

type launchdFault struct {
	// alongside changes the world outside the CLI when the fault fires, with
	// the manager lock held: after the effect of a failing call, or before a
	// quiet one answers, so its reply already shows the change.
	alongside func()
	verb      string
	nth, mode int
}

func (f launchdFault) String() string {
	return fmt.Sprintf("%s#%d/%s", f.verb, f.nth, [...]string{"before", "after", "cancel", "quiet"}[f.mode])
}

// launchdJob is what launchd holds for one label in the GUI domain.
type launchdJob struct {
	main   *fakeDaemon
	exit   *int // last exit status; exclusive with signal
	signal *int
	// spawned is the process of a run launchd began on its own, between
	// its spawn and its exec of the daemon.
	spawned *exec.Cmd
	path    string // the path it was bootstrapped from
	loaded  []byte // the bootstrapped plist; nil when the label is not loaded
	runs    uint64
	// relaunch counts the observations left before launchd relaunches a job
	// whose last run failed ("spawn scheduled"); recovers decides whether
	// that run serves or fails again.
	relaunch int
	// spawning answers this many more observations as xpcproxy, after
	// which spawned execs the daemon.
	spawning int
	recovers bool
	// resetRuns makes the relaunch report a fresh run count, as after a
	// re-registration.
	resetRuns bool
	// replaced: another client kickstarts the job once its draining daemon
	// has exited.
	replaced bool
	// bootingOut: a bootout was submitted; launchd still lists the job as
	// SIGTERMed for one more print, then drops it.
	bootingOut bool
}

// stopSpawn ends a run still between spawn and exec.
func (job *launchdJob) stopSpawn() {
	if job.spawned != nil {
		_ = job.spawned.Process.Kill()
		job.spawned = nil
	}
	job.spawning = 0
}

type fakeLaunchd struct {
	procCtx  context.Context
	checker  *testwire.Checker
	labels   map[string]string // label -> the plist path the CLI uses for it
	jobs     map[string]*launchdJob
	disabled map[string]bool
	counts   map[string]int
	fault    *launchdFault
	cancel   context.CancelFunc
	home     string
	// broken answers print with output the CLI cannot interpret: an
	// unexpected status or malformed text.
	broken     string
	daemons    []*fakeDaemon
	calls      [][]string
	violations []string
	mu         sync.Mutex
	uid        int
	nextID     int
	fired      bool
	// noDomain answers every domain call as launchd without a GUI session.
	noDomain bool
	// patient marks a command that waits for a start long enough for
	// launchd's throttle, so a scheduled relaunch happens during it. Shorter
	// commands see the relaunch still scheduled.
	patient bool
	// lingering: launchd removes a booted-out job asynchronously, listing
	// it once more as SIGTERMed, so the CLI polls for its removal.
	lingering bool
}

func newFakeLaunchd(ctx context.Context, checker *testwire.Checker, home string, labels map[string]string) *fakeLaunchd {
	return &fakeLaunchd{procCtx: ctx, checker: checker, home: home, uid: os.Getuid(), labels: labels, jobs: map[string]*launchdJob{}, disabled: map[string]bool{}, counts: map[string]int{}}
}

func (m *fakeLaunchd) job(label string) *launchdJob {
	if m.jobs[label] == nil {
		m.jobs[label] = &launchdJob{}
	}
	return m.jobs[label]
}

func (m *fakeLaunchd) violate(format string, args ...any) {
	m.violations = append(m.violations, fmt.Sprintf(format, args...))
}

func (m *fakeLaunchd) report(format string, args ...any) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.violate(format, args...)
}

func (m *fakeLaunchd) domain() string { return "gui/" + strconv.Itoa(m.uid) }

// run answers one launchctl call.
func (m *fakeLaunchd) run(ctx context.Context, args ...string) (string, string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.calls = append(m.calls, slices.Clone(args))
	verb := args[0]
	m.counts[verb]++
	var armed *launchdFault
	if f := m.fault; f != nil && !m.fired && f.verb == verb && f.nth == m.counts[verb] {
		armed = f
		m.fired = true
	}
	if armed != nil && armed.mode == launchdFaultQuiet {
		if armed.alongside != nil {
			armed.alongside()
		}
		return m.apply(args)
	}
	if armed != nil && armed.mode == launchdFaultBefore {
		if armed.alongside != nil {
			armed.alongside()
		}
		return "", "injected failure\n", launchctlExitError(1)
	}
	stdout, stderr, err := m.apply(args)
	if armed == nil {
		return stdout, stderr, err
	}
	if armed.alongside != nil {
		armed.alongside()
	}
	switch armed.mode {
	case launchdFaultCancel:
		if m.cancel != nil {
			m.cancel()
			<-ctx.Done()
			return "", "", ctx.Err()
		}
	case launchdFaultAfter:
		return "", "reply lost\n", launchctlExitError(1)
	}
	return stdout, stderr, err
}

// labelOf answers the label of a service target in this user's GUI domain.
func (m *fakeLaunchd) labelOf(target string) (string, bool) {
	label, ok := strings.CutPrefix(target, m.domain()+"/")
	return label, ok && label != ""
}

func (m *fakeLaunchd) apply(args []string) (string, string, error) {
	verb := args[0]
	if m.noDomain && verb != "print-disabled" {
		return "", fmt.Sprintf("Bad request.\nCould not find domain for user gui: %d\n", m.uid), launchctlExitError(112)
	}
	switch verb {
	case "print-disabled":
		if len(args) != 2 || args[1] != m.domain() {
			return "", "Usage: launchctl print-disabled <domain-target>\n", launchctlExitError(64)
		}
		var out strings.Builder
		out.WriteString("disabled services = {\n")
		labels := make([]string, 0, len(m.disabled))
		for label := range m.disabled {
			labels = append(labels, label)
		}
		slices.Sort(labels)
		for _, label := range labels {
			state := "enabled"
			if m.disabled[label] {
				state = "disabled"
			}
			fmt.Fprintf(&out, "\t%q => %s\n", label, state)
		}
		out.WriteString("}\n")
		return out.String(), "", nil
	case "print":
		label, ok := m.labelOf(args[len(args)-1])
		if len(args) != 2 || !ok {
			return "", "Usage: launchctl print <service-target>\n", launchctlExitError(64)
		}
		switch m.broken {
		case "status":
			return "", "Could not print domain: 125: Domain does not support specified action\n", launchctlExitError(125)
		case "malformed":
			return "malformed manager output\n", "", nil
		}
		job := m.job(label)
		if job.loaded == nil {
			return "", fmt.Sprintf("Could not find service %q in domain for user gui: %d\n", label, m.uid), launchctlExitError(113)
		}
		output := m.print(label, job)
		if job.bootingOut {
			*job = launchdJob{}
		}
		return output, "", nil
	case "bootstrap":
		if len(args) != 3 || args[1] != m.domain() {
			return "", "Usage: launchctl bootstrap <domain-target> <path>\n", launchctlExitError(64)
		}
		data, err := os.ReadFile(args[2])
		if err != nil {
			return "", "Bootstrap failed: 2: No such file or directory\n", launchctlExitError(2)
		}
		document, ok := parsePlist(data)
		if !ok || document.label == "" {
			return "", "Bootstrap failed: 22: Invalid argument\n", launchctlExitError(22)
		}
		job := m.job(document.label)
		switch {
		case job.loaded != nil:
			return "", "Bootstrap failed: 5: Input/output error\n", launchctlExitError(5)
		case m.disabled[document.label]:
			return "", "Bootstrap failed: 119: Service is disabled\n", launchctlExitError(119)
		}
		if len(m.live()) > 0 {
			m.violate("bootstrap while a daemon holds the home")
		}
		*job = launchdJob{loaded: data, path: args[2]}
		// RunAtLoad.
		return "", "", m.spawn(job)
	case "kickstart":
		if len(args) != 2 {
			// The CLI never passes -k, which would kill a running job.
			m.violate("kickstart with options: %v", args)
		}
		label, ok := m.labelOf(args[len(args)-1])
		if !ok || m.job(label).loaded == nil {
			return "", "Could not find service\n", launchctlExitError(113)
		}
		if m.disabled[label] {
			return "", "Could not kickstart service: 119: Service is disabled\n", launchctlExitError(119)
		}
		job := m.job(label)
		m.settle(job)
		if job.main.isAlive() || job.spawning > 0 {
			return "", "", nil
		}
		if len(m.live()) > 0 {
			m.violate("kickstart while a daemon holds the home")
		}
		job.relaunch = 0
		return "", "", m.spawn(job)
	case "bootout":
		label, ok := m.labelOf(args[len(args)-1])
		if len(args) != 2 || !ok {
			return "", "Usage: launchctl bootout <service-target>\n", launchctlExitError(64)
		}
		job := m.job(label)
		if job.loaded == nil {
			return "", "Boot-out failed: 3: No such process\n", launchctlExitError(3)
		}
		if job.bootingOut {
			return "", "Boot-out failed: 36: Operation now in progress\n", launchctlExitError(36)
		}
		if job.main.isAlive() {
			// launchd sends SIGTERM; the daemon drains and exits.
			job.main.exit(false)
		}
		job.stopSpawn()
		if m.lingering {
			*job = launchdJob{loaded: job.loaded, path: job.path, runs: job.runs, bootingOut: true}
		} else {
			*job = launchdJob{}
		}
		return "", "", nil
	case "enable", "disable":
		label, ok := m.labelOf(args[len(args)-1])
		if !ok {
			return "", "Usage\n", launchctlExitError(64)
		}
		m.disabled[label] = verb == "disable"
		return "", "", nil
	}
	return "", "Unrecognized subcommand: " + verb + "\n", launchctlExitError(64)
}

// spawn starts a run of the loaded job: a daemon for its home. A daemon
// refuses a home another one holds and exits 75, which launchd relaunches.
func (m *fakeLaunchd) spawn(job *launchdJob) error {
	if len(m.live()) > 0 {
		job.runs++
		refused := 75
		job.exit, job.signal = &refused, nil
		job.relaunch, job.recovers = 2, true
		return nil
	}
	started, err := m.startDaemon()
	if err != nil {
		return err
	}
	job.main = started
	job.runs++
	return nil
}

func (m *fakeLaunchd) startDaemon() (*fakeDaemon, error) {
	m.nextID++
	started, err := startFakeDaemon(m.procCtx, m.checker, m.home, fmt.Sprintf("instance-%d", m.nextID), m)
	if err != nil {
		return nil, err
	}
	m.daemons = append(m.daemons, started)
	return started, nil
}

// settle records a run that ended on its own since the last observation. Only
// a daemon's clean exit after its shutdown does; crashes go through crash.
func (m *fakeLaunchd) settle(job *launchdJob) {
	if job.main != nil && !job.main.isAlive() {
		job.main = nil
		zero := 0
		job.exit, job.signal = &zero, nil
		if job.replaced {
			job.replaced = false
			if err := m.spawn(job); err != nil {
				m.violate("replacement: %v", err)
			}
		}
	}
}

// crash ends the job's daemon with SIGKILL. With relaunch launchd starts a
// replacement at once; otherwise it schedules one after the given number of
// observations.
func (m *fakeLaunchd) crash(label string, relaunch int, recovers bool) {
	job := m.job(label)
	if !job.main.isAlive() {
		return
	}
	job.main.exit(true)
	job.main = nil
	killed := 9
	job.exit, job.signal = nil, &killed
	if relaunch == 0 {
		if err := m.spawn(job); err != nil {
			m.violate("relaunch after crash: %v", err)
		}
		return
	}
	job.relaunch, job.recovers = relaunch, recovers
}

// replace has another client kickstart the job whose daemon is draining, so
// a new run starts as soon as that daemon exits.
func (m *fakeLaunchd) replace(draining *fakeDaemon) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, job := range m.jobs {
		if job.main == draining {
			job.replaced = true
		}
	}
}

// beginSpawn starts a run launchd began on its own, which execs the daemon
// after the given number of observations.
func (m *fakeLaunchd) beginSpawn(job *launchdJob, observations int) error {
	process, err := startProcess(m.procCtx)
	if err != nil {
		return err
	}
	go func() { _ = process.Wait() }()
	job.spawned, job.spawning = process, observations
	job.runs++
	return nil
}

// advance moves a scheduled relaunch or a spawn one observation on.
func (m *fakeLaunchd) advance(job *launchdJob) {
	m.settle(job)
	if job.spawning > 0 {
		job.spawning--
		if job.spawning == 0 {
			job.stopSpawn()
			if err := m.spawn(job); err != nil {
				m.violate("exec after spawn: %v", err)
			}
			job.runs--
		}
		return
	}
	if !m.patient || job.relaunch == 0 || job.main.isAlive() {
		return
	}
	job.relaunch--
	if job.relaunch > 0 {
		return
	}
	if job.resetRuns {
		job.runs, job.resetRuns = 0, false
	}
	if job.recovers {
		if err := m.spawn(job); err != nil {
			m.violate("relaunch: %v", err)
		}
		return
	}
	// The relaunched daemon refuses the home again.
	job.runs++
	refused := 75
	job.exit, job.signal = &refused, nil
	job.relaunch = 2
}

// print renders launchctl print for a loaded job from the captured macOS
// output.
func (m *fakeLaunchd) print(label string, job *launchdJob) string {
	m.advance(job)
	template, err := os.ReadFile("../platform/loginservice/testdata/launchd/idle.txt")
	if err != nil {
		m.violate("read launchd fixture: %v", err)
		return ""
	}
	document, _ := parsePlist(job.loaded)
	text := string(template)
	// Replace the argument and environment blocks with the loaded plist's.
	text = replaceBlock(text, "arguments", document.arguments)
	environment := []string{"OSLogRateLimit => 64"}
	for _, key := range document.environmentKeys {
		environment = append(environment, key+" => "+document.environment[key])
	}
	environment = append(environment, "XPC_SERVICE_NAME => "+label)
	text = replaceBlock(text, "environment", environment)
	state := "not running"
	var history []string
	switch {
	case job.bootingOut:
		state = "SIGTERMed"
	case job.spawning > 0:
		state = "xpcproxy"
	case job.main.isAlive():
		state = "running"
	case job.relaunch > 0:
		state = "spawn scheduled"
	}
	switch {
	case job.spawning > 0:
		history = append(history, "\tpid = "+strconv.Itoa(job.spawned.Process.Pid))
	case job.main.isAlive():
		history = append(history, "\tpid = "+strconv.Itoa(job.main.pid()))
	}
	switch {
	case job.signal != nil:
		history = append(history, fmt.Sprintf("\tlast terminating signal = Killed: %d", *job.signal))
	case job.exit != nil && *job.exit == 75:
		history = append(history, "\tlast exit code = 75: EX_TEMPFAIL")
	case job.exit != nil:
		history = append(history, "\tlast exit code = "+strconv.Itoa(*job.exit))
	case job.main.isAlive() || job.spawning > 0 || job.bootingOut:
		history = append(history, "\tlast exit code = (never exited)")
	}
	program := ""
	if len(document.arguments) > 0 {
		program = document.arguments[0]
	}
	activeCount := "0"
	if job.main.isAlive() || job.spawning > 0 {
		activeCount = "1"
	}
	replacements := []string{
		"\tactive count = 0\n", "\tactive count = " + activeCount + "\n",
		"\tstate = not running\n", "\tstate = " + state + "\n",
		"\truns = 1\n", "\truns = " + strconv.FormatUint(job.runs, 10) + "\n",
		"\tlast exit code = 0\n", strings.Join(append(history, ""), "\n"),
		"@UID@", strconv.Itoa(m.uid),
		"@LABEL@", label,
		"@PATH@", job.path,
		"@LOG@", filepath.Join(m.home, "daemon.log"),
		"@PROGRAM@", program,
	}
	return strings.NewReplacer(replacements...).Replace(text)
}

// replaceBlock swaps the lines of one top-level block of launchctl print.
func replaceBlock(text, name string, lines []string) string {
	head := "\t" + name + " = {\n"
	start := strings.Index(text, head)
	if start < 0 {
		return text
	}
	end := strings.Index(text[start:], "\n\t}\n")
	var body strings.Builder
	for _, line := range lines {
		body.WriteString("\t\t")
		body.WriteString(line)
		body.WriteString("\n")
	}
	return text[:start] + head + body.String() + "\t}\n" + text[start+end+len("\n\t}\n"):]
}

// plistDocument is what the fake reads from a plist, independently of the
// production parser: the label, arguments, and environment.
type plistDocument struct {
	environment     map[string]string
	label           string
	arguments       []string
	environmentKeys []string
}

// parsePlist reads the top-level Label, ProgramArguments and
// EnvironmentVariables of a property list.
func parsePlist(data []byte) (plistDocument, bool) {
	document := plistDocument{environment: map[string]string{}}
	decoder := xml.NewDecoder(bytes.NewReader(data))
	decoder.Strict = false
	depth, key, nestedKey := 0, "", ""
	section := ""
	for {
		token, err := decoder.Token()
		if errors.Is(err, io.EOF) {
			return document, depth == 0
		}
		if err != nil {
			return document, false
		}
		switch token := token.(type) {
		case xml.StartElement:
			depth++
			switch token.Name.Local {
			case "key", "string":
				var text string
				if err = decoder.DecodeElement(&text, &token); err != nil {
					return document, false
				}
				depth--
				switch {
				case token.Name.Local == "key" && depth == 2:
					key = text
				case token.Name.Local == "key" && section == "environment":
					nestedKey = text
				case depth == 2 && key == "Label":
					document.label = text
				case section == "arguments":
					document.arguments = append(document.arguments, text)
				case section == "environment":
					document.environment[nestedKey] = text
					document.environmentKeys = append(document.environmentKeys, nestedKey)
				}
			case "array":
				if depth == 3 && key == "ProgramArguments" {
					section = "arguments"
				}
			case "dict":
				if depth == 3 && key == "EnvironmentVariables" {
					section = "environment"
				}
			}
		case xml.EndElement:
			depth--
			if depth == 2 {
				section = ""
			}
		}
	}
}

func (m *fakeLaunchd) live() []*fakeDaemon {
	var alive []*fakeDaemon
	for _, d := range m.daemons {
		if d.isAlive() {
			alive = append(alive, d)
		}
	}
	return alive
}

func (m *fakeLaunchd) close() {
	m.mu.Lock()
	for _, job := range m.jobs {
		job.stopSpawn()
	}
	m.mu.Unlock()
	for _, d := range m.daemons {
		d.exit(true)
	}
}
