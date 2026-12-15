package loginservice

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"
)

const daemonMarker = "# albedo daemon service v1\n"

// Exit statuses with which the daemon refuses its home. A restart cannot help
// either one, so a service manager must not restart the daemon after them.
const (
	// ExitHomeInUse: another daemon or maintenance command holds the home.
	ExitHomeInUse = 75
	// ExitNewerStorage: a newer albedo upgraded the home's storage past what
	// this build reads.
	ExitNewerStorage = 78
)

// ExitReason names a refusal exit status, or "" for any other status.
func ExitReason(status int) string {
	switch status {
	case ExitHomeInUse:
		return "home in use"
	case ExitNewerStorage:
		return "home upgraded by a newer albedo"
	}
	return ""
}

// restartExempt is the systemd RestartPreventExitStatus value, as written in
// the unit and as systemctl show reports it.
var restartExempt = fmt.Sprintf("%d %d", ExitHomeInUse, ExitNewerStorage)

// formerRestartExempt is the value units generated before ExitNewerStorage
// carry. They stay owned, so albedo daemon install rewrites them.
var formerRestartExempt = strconv.Itoa(ExitHomeInUse)

type DaemonUnit struct {
	path, name, home string
	declarative      bool
}

func ForDaemon(home string) (DaemonUnit, error) {
	service, err := For("daemon", home)
	if err != nil {
		return DaemonUnit{}, err
	}
	return DaemonUnit{path: service.path, name: service.name, home: home}, nil
}

type ServiceFileKind string

const (
	AbsentFile  ServiceFileKind = "absent"
	OwnedFile   ServiceFileKind = "owned"
	ForeignFile ServiceFileKind = "foreign"
	// DeclaredFile means a file exists under the stable declarative name. Its
	// content is never read: the loaded registration is what the CLI controls.
	DeclaredFile ServiceFileKind = "declared"
)

type Definition struct {
	Environment map[string]string
	Executable  string
}

type Observation struct {
	// Launchd.Definition is the loaded registration; drift compares it with Definition.
	Launchd    *LaunchdObservation
	Properties map[string]string
	Info       os.FileInfo
	// Definition is parsed from an owned service file; for a declarative unit
	// it is the loaded definition, so file-versus-loaded drift never applies.
	Definition       Definition
	LoadedDefinition Definition
	File             ServiceFileKind
	Problem          string
	Data             []byte
	Available        bool
}

func (s DaemonUnit) Name() string { return s.name }
func (s DaemonUnit) Path() string { return s.path }

func (s DaemonUnit) Run(ctx context.Context, verb string) error {
	if UsesLaunchd() {
		return errors.New("systemd operations are unavailable under launchd")
	}
	budget := 15 * time.Second
	if verb == "stop" {
		budget = 60 * time.Second
	}
	_, err := s.command(ctx, budget, verb, s.name)
	return err
}

func (s DaemonUnit) Reload(ctx context.Context) error {
	if UsesLaunchd() {
		return errors.New("systemd operations are unavailable under launchd")
	}
	_, err := s.command(ctx, 15*time.Second, "daemon-reload")
	return err
}

// Systemctl runs one `systemctl --user` command, given without "--user", and
// answers its combined output.
type Systemctl func(ctx context.Context, args ...string) (string, error)

// systemctl stands in for the user manager of daemon units when set.
var systemctl Systemctl

// UseSystemctl answers daemon-unit manager calls with run instead of executing
// systemctl, until restore is called. It exists for in-process tests of the
// service reconciler, which must not run in parallel with each other.
func UseSystemctl(run Systemctl) (restore func()) {
	previous := systemctl
	systemctl = run
	return func() { systemctl = previous }
}

func (s DaemonUnit) command(ctx context.Context, budget time.Duration, args ...string) (string, error) {
	name := os.Getenv("ALBEDO_SYSTEMCTL")
	if name == "" {
		name = "systemctl"
	}
	ctx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	var output []byte
	var err error
	if run := systemctl; run != nil {
		var text string
		text, err = run(ctx, args...)
		output = []byte(text)
	} else {
		output, err = exec.CommandContext(ctx, name, append([]string{"--user"}, args...)...).CombinedOutput() //nolint:gosec // G204: invokes systemctl (or ALBEDO_SYSTEMCTL test override)
	}
	if err != nil {
		return "", fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, strings.TrimSpace(string(output)))
	}
	return string(output), nil
}

const properties = "LoadState,ActiveState,SubState,MainPID,InvocationID,Job,FragmentPath,DropInPaths,TriggeredBy,ExecStart,ExecCondition,ExecStartPre,ExecStartPost,ExecStop,ExecStopPost,Environment,EnvironmentFiles,KillMode,Restart,RestartUSec,RestartPreventExitStatus,RestartForceExitStatus,NeedDaemonReload,Type,ExitType,RemainAfterExit,KillSignal,SendSIGHUP,SendSIGKILL,FinalKillSignal,TimeoutStopUSec,TimeoutStopFailureMode,StartLimitIntervalUSec,StartLimitBurst,StandardOutput,StandardError,UnitFileState,Result,NRestarts,ExecMainStatus"

func (s DaemonUnit) observe(ctx context.Context) (Observation, error) {
	if UsesLaunchd() {
		return s.observeLaunchd(ctx)
	}
	observation := Observation{File: AbsentFile, Properties: map[string]string{}}
	if runtime.GOOS != "linux" {
		return observation, nil
	}
	if err := s.inspectUnitFile(&observation); err != nil {
		return observation, err
	}
	if systemdUnavailable(observation) {
		return observation, nil
	}
	output, err := s.command(ctx, 15*time.Second, "show", s.name, "--all", "--property="+properties)
	if err != nil {
		return observation, err
	}
	observation.Available = true
	for line := range strings.SplitSeq(output, "\n") {
		key, value, ok := strings.Cut(line, "=")
		if ok {
			observation.Properties[key] = value
		}
	}
	if observation.Properties["LoadState"] == "" {
		return observation, errors.New("systemctl returned no unit load state")
	}
	if (observation.File == OwnedFile || observation.File == DeclaredFile) && observation.Problem == "" && observation.Properties["LoadState"] == "loaded" {
		observation.LoadedDefinition, observation.Problem = s.loadedContract(observation)
		if s.declarative && observation.Problem == "" {
			observation.Definition = observation.LoadedDefinition
		}
	}
	return observation, nil
}

func (s DaemonUnit) inspectUnitFile(observation *Observation) error {
	info, err := os.Lstat(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	observation.Info = info
	switch {
	case s.declarative:
		observation.File = DeclaredFile
	case info.Mode().IsRegular():
		observation.File = ForeignFile
		observation.Data, err = readServiceFile(s.path)
		if err != nil {
			return err
		}
		if bytes.HasPrefix(observation.Data, []byte(daemonMarker)) {
			observation.File = OwnedFile
			if observation.Definition, err = s.parseDefinition(observation.Data); err != nil {
				observation.Problem = err.Error()
			}
		}
	default:
		observation.File = ForeignFile
	}
	return nil
}

func systemdUnavailable(observation Observation) bool {
	if systemctl != nil || observation.File != AbsentFile {
		return false
	}
	override := os.Getenv("ALBEDO_SYSTEMCTL")
	name := override
	if name == "" {
		name = "systemctl"
	}
	if _, err := exec.LookPath(name); errors.Is(err, exec.ErrNotFound) || errors.Is(err, os.ErrNotExist) {
		return true
	}
	if override == "" {
		if _, bootErr := os.Stat("/run/systemd/system"); errors.Is(bootErr, os.ErrNotExist) {
			return true
		}
	}
	return false
}

const serviceFileLimit = 64 * 1024

func readServiceFile(path string) ([]byte, error) {
	file, err := os.Open(path) //nolint:gosec // G304: reads service unit file at configured unit path
	if err != nil {
		return nil, err
	}
	defer func() { _ = file.Close() }()
	data, err := io.ReadAll(io.LimitReader(file, serviceFileLimit+1))
	if err != nil {
		return nil, err
	}
	if len(data) > serviceFileLimit {
		return nil, fmt.Errorf("service file exceeds 64 KiB: %s", path)
	}
	return data, nil
}

func (s DaemonUnit) Render(definition Definition) ([]byte, error) {
	if UsesLaunchd() {
		return s.renderLaunchd(definition)
	}
	if !filepath.IsAbs(definition.Executable) || strings.ContainsAny(definition.Executable, "\x00\n\r;{}") {
		return nil, errors.New("service requires an absolute executable path without control characters or semicolons/braces")
	}
	if definition.Environment["ALBEDO_HOME"] != s.home {
		return nil, errors.New("service home does not match")
	}
	var data strings.Builder
	fmt.Fprintf(&data, "%s[Unit]\nDescription=albedo daemon\nStartLimitIntervalSec=60\nStartLimitBurst=5\n\n[Service]\nType=exec\nExecStart=:%s daemon --serve\n", daemonMarker, unitQuote(definition.Executable))
	keys := make([]string, 0, len(definition.Environment))
	for key := range definition.Environment {
		keys = append(keys, key)
	}
	slices.Sort(keys)
	for _, key := range keys {
		if key != "ALBEDO_HOME" && key != "PATH" && key != "ALBEDO_DAEMON" && key != "ALBEDO_ROOT" {
			return nil, fmt.Errorf("unsupported service environment key %s", key)
		}
		if strings.ContainsAny(definition.Environment[key], "\x00\n\r") {
			return nil, fmt.Errorf("invalid service environment value for %s", key)
		}
		fmt.Fprintln(&data, "Environment="+unitQuote(key+"="+definition.Environment[key]))
	}
	fmt.Fprintf(&data, "KillMode=process\nRestart=on-failure\nRestartSec=3\nRestartPreventExitStatus=%s\nTimeoutStopSec=45\nStandardOutput=%s\nStandardError=%s\n\n[Install]\nWantedBy=default.target\n", restartExempt, strings.ReplaceAll("append:"+filepath.Join(s.home, "daemon.log"), "%", "%%"), strings.ReplaceAll("append:"+filepath.Join(s.home, "daemon.log"), "%", "%%"))
	return []byte(data.String()), nil
}

func (s DaemonUnit) Capture() (Definition, error) {
	executable, err := Executable()
	if err != nil {
		return Definition{}, err
	}
	definition := Definition{Executable: executable, Environment: map[string]string{"ALBEDO_HOME": s.home}}
	for _, key := range []string{"PATH", "ALBEDO_DAEMON", "ALBEDO_ROOT"} {
		value := os.Getenv(key)
		if value != "" && (key != "ALBEDO_DAEMON" || !strings.HasPrefix(value, "/nix/store/")) {
			definition.Environment[key] = value
		}
	}
	return definition, nil
}

func (s DaemonUnit) parseDefinition(data []byte) (Definition, error) {
	definition := Definition{Environment: map[string]string{}}
	for line := range strings.SplitSeq(string(data), "\n") {
		if value, ok := strings.CutPrefix(line, "Environment="); ok {
			assignment, err := strconv.Unquote(value)
			if err != nil {
				return definition, errors.New("unrecognized unit environment")
			}
			key, value, ok := strings.Cut(strings.ReplaceAll(assignment, "%%", "%"), "=")
			if !ok {
				return definition, errors.New("invalid unit environment")
			}
			definition.Environment[key] = value
		}
		if value, ok := strings.CutPrefix(line, "ExecStart=:"); ok {
			value, ok = strings.CutSuffix(value, " daemon --serve")
			if !ok {
				return definition, errors.New("unrecognized unit command")
			}
			executable, err := strconv.Unquote(value)
			if err != nil {
				return definition, errors.New("unrecognized unit executable")
			}
			definition.Executable = strings.ReplaceAll(executable, "%%", "%")
		}
	}
	expected, err := s.Render(definition)
	if err != nil {
		return definition, err
	}
	former := bytes.Replace(expected, []byte("RestartPreventExitStatus="+restartExempt+"\n"), []byte("RestartPreventExitStatus="+formerRestartExempt+"\n"), 1)
	if !bytes.Equal(data, expected) && !bytes.Equal(data, former) {
		return definition, errors.New("unit contains edits outside the generated service format")
	}
	return definition, nil
}

func (s DaemonUnit) loadedContract(observation Observation) (Definition, string) {
	properties := observation.Properties
	if problem := s.validateLoadedProperties(properties); problem != "" {
		return Definition{}, problem
	}
	executable, ok := parseLoadedExecStart(properties["ExecStart"])
	if !ok {
		return Definition{}, "unsupported loaded property ExecStart"
	}
	actualEnvironment, problem := parseLoadedEnvironment(properties["Environment"])
	if problem != "" {
		return Definition{}, problem
	}
	loaded := Definition{
		Executable:  executable,
		Environment: actualEnvironment,
	}
	if _, err := s.Render(loaded); err != nil {
		return Definition{}, "unsupported loaded Environment or executable"
	}
	return loaded, ""
}

func (s DaemonUnit) validateLoadedProperties(properties map[string]string) string {
	expected := []struct{ key, value string }{
		{"FragmentPath", s.path},
		{"TriggeredBy", ""},
		{"ExecCondition", ""},
		{"ExecStartPre", ""},
		{"ExecStartPost", ""},
		{"ExecStop", ""},
		{"ExecStopPost", ""},
		{"EnvironmentFiles", ""},
		{"Type", "exec"},
		{"RemainAfterExit", "no"},
		{"KillMode", "process"},
		{"Restart", "on-failure"},
		{"RestartForceExitStatus", ""},
		{"KillSignal", "15"},
		{"SendSIGHUP", "no"},
		{"SendSIGKILL", "yes"},
		{"FinalKillSignal", "9"},
		{"TimeoutStopUSec", "45s"},
		{"RestartUSec", "3s"},
		{"StartLimitIntervalUSec", "1min"},
		{"StartLimitBurst", "5"},
		{"StandardOutput", "append"},
		{"StandardError", "append"},
	}
	for _, property := range expected {
		if properties[property.key] != property.value {
			return "unsupported loaded property " + property.key
		}
	}
	if !allowedDaemonDropIns(properties["DropInPaths"]) {
		return "unsupported loaded property DropInPaths"
	}
	stopFailureMode := "terminate"
	if properties["DropInPaths"] != "" {
		stopFailureMode = "abort"
	}
	if properties["TimeoutStopFailureMode"] != stopFailureMode {
		return "unsupported loaded property TimeoutStopFailureMode"
	}
	// Before systemd 250, services always followed the main process.
	if properties["ExitType"] != "" && properties["ExitType"] != "main" {
		return "unsupported loaded property ExitType"
	}
	if exempt := properties["RestartPreventExitStatus"]; exempt != restartExempt && exempt != formerRestartExempt {
		return "unsupported loaded property RestartPreventExitStatus"
	}
	return ""
}

func parseLoadedExecStart(raw string) (string, bool) {
	command, ok := strings.CutPrefix(raw, "{ path=")
	if !ok {
		return "", false
	}
	executable, _, ok := strings.Cut(command, " ; argv[]=")
	if !ok {
		return "", false
	}
	prefix := "{ path=" + executable + " ; argv[]=" + executable + " daemon --serve ; "
	if !strings.HasPrefix(raw, prefix) || strings.Count(raw, "{ path=") != 1 {
		return "", false
	}
	return executable, true
}

func parseLoadedEnvironment(raw string) (map[string]string, string) {
	environment, err := splitWords(raw)
	if err != nil {
		return nil, "unrecognized loaded Environment"
	}
	actualEnvironment := make(map[string]string, len(environment))
	for _, entry := range environment {
		key, value, ok := strings.Cut(entry, "=")
		if _, duplicate := actualEnvironment[key]; !ok || duplicate {
			return nil, "unsupported loaded Environment"
		}
		actualEnvironment[key] = value
	}
	return actualEnvironment, ""
}

// RemovedButLoaded reports this CLI's unit whose file is gone while the
// manager still holds the definition it loaded from that file, disabled and
// with no process or job, as an uninstall whose daemon-reload failed leaves
// it. Only a daemon-reload remains to finish the removal, and a new file may
// replace it. A unit still enabled lost its file some other way; without the
// file its enablement cannot be undone, so it stays unsupported.
//
// Under launchd it reports this CLI's agent still loaded from its own path
// after its plist was removed, by whatever means; a bootout finishes the
// removal. A competing registration replaces the observation's problem, so
// it is not reported.
func (s DaemonUnit) RemovedButLoaded(observation Observation) bool {
	if observation.Launchd != nil {
		return !s.declarative && observation.File == AbsentFile && observation.Launchd.Loaded && observation.Problem == launchdRemovedProblem
	}
	p := observation.Properties
	return !s.declarative && observation.File == AbsentFile && observation.Problem == "" && p["LoadState"] == "loaded" && p["FragmentPath"] == s.path && p["MainPID"] == "0" && p["Job"] == "" && p["UnitFileState"] != "enabled"
}

var ErrServiceFileNotOwned = errors.New("service file is not owned by albedo")

func (observation Observation) FileOwnershipError() error {
	if observation.File == DeclaredFile {
		return fmt.Errorf("%w; manage it through its declaration owner, such as home-manager", ErrServiceFileNotOwned)
	}
	if observation.Problem != "" {
		return fmt.Errorf("%w: %s", ErrServiceFileNotOwned, observation.Problem)
	}
	return ErrServiceFileNotOwned
}

// CheckFileOwnership is read-only and runs before launcher.lock can be created.
// Only absent files and this CLI's exact regular generated files permit installation.
func (s DaemonUnit) CheckFileOwnership() error {
	if other, exists := s.companion(); exists {
		if _, err := os.Lstat(other.path); err == nil || !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("%w: another daemon service file exists at %s; inspect with albedo daemon status", ErrServiceFileNotOwned, other.path)
		}
	}
	if s.declarative {
		return Observation{File: DeclaredFile}.FileOwnershipError()
	}
	info, err := os.Lstat(s.path)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return nil
	case err != nil:
		return fmt.Errorf("%w: %w", ErrServiceFileNotOwned, err)
	case info.Mode()&os.ModeSymlink != 0:
		return fmt.Errorf("%w: generated service file is a symlink", ErrServiceFileNotOwned)
	case !info.Mode().IsRegular():
		return fmt.Errorf("%w: service file is not a regular file", ErrServiceFileNotOwned)
	}
	data, err := readServiceFile(s.path)
	if err != nil {
		return fmt.Errorf("%w: %w", ErrServiceFileNotOwned, err)
	}
	if strings.HasSuffix(s.path, ".plist") {
		_, err = s.parseLaunchdDefinition(data)
	} else {
		_, err = s.parseDefinition(data)
	}
	if err != nil {
		return fmt.Errorf("%w: %w", ErrServiceFileNotOwned, err)
	}
	return nil
}

func allowedDaemonDropIns(value string) bool {
	if value == "" {
		return true
	}
	const vendorPath = "/usr/lib/systemd/user/service.d/10-timeout-abort.conf"
	if value != vendorPath {
		return false
	}
	data, err := os.ReadFile(vendorPath)
	if err != nil {
		return false
	}
	var directives []string
	for line := range strings.SplitSeq(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line != "" && !strings.HasPrefix(line, "#") && !strings.HasPrefix(line, ";") {
			directives = append(directives, line)
		}
	}
	return slices.Equal(directives, []string{"[Service]", "TimeoutStopFailureMode=abort"})
}

func splitWords(input string) ([]string, error) {
	var words []string
	for input = strings.TrimSpace(input); input != ""; input = strings.TrimSpace(input) {
		if input[0] != '"' {
			index := strings.IndexAny(input, " \t")
			if index < 0 {
				words = append(words, input)
				break
			}
			words = append(words, input[:index])
			input = input[index:]
			continue
		}
		end := 1
		for end < len(input) {
			if input[end] == '\\' {
				end += 2
				continue
			}
			if input[end] == '"' {
				break
			}
			end++
		}
		if end >= len(input) {
			return nil, errors.New("unterminated quoted word")
		}
		word, err := strconv.Unquote(strings.NewReplacer(`\\`, `\\`, `\$`, `$`, "\\`", "`").Replace(input[:end+1]))
		if err != nil {
			return nil, err
		}
		words = append(words, word)
		input = input[end+1:]
	}
	return words, nil
}

func (s DaemonUnit) Publish(data []byte) (os.FileInfo, error) {
	return publishServiceFile(s.path, data)
}

func publishServiceFile(path string, data []byte) (os.FileInfo, error) {
	directory := filepath.Dir(path)
	if err := os.MkdirAll(directory, 0o700); err != nil {
		return nil, err
	}
	file, err := os.CreateTemp(directory, ".albedo-unit-*")
	if err != nil {
		return nil, err
	}
	defer func() { _ = os.Remove(file.Name()) }()
	if err = file.Chmod(0o600); err == nil {
		_, err = file.Write(data)
	}
	if err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err == nil {
		err = closeErr
	}
	if err != nil {
		return nil, err
	}
	if err = os.Rename(file.Name(), path); err != nil {
		return nil, err
	}
	dir, err := os.Open(directory) //nolint:gosec // G304: opens service unit directory for fsync
	if err != nil {
		return nil, err
	}
	defer func() { _ = dir.Close() }()
	if err = dir.Sync(); err != nil {
		return nil, err
	}
	return os.Lstat(path)
}

func (s DaemonUnit) Unchanged(info os.FileInfo, data []byte) bool {
	current, err := os.Lstat(s.path)
	if err != nil || !current.Mode().IsRegular() || !os.SameFile(info, current) {
		return false
	}
	bytesNow, err := os.ReadFile(s.path)
	return err == nil && bytes.Equal(data, bytesNow)
}
