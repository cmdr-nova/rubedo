package loginservice

import (
	"bytes"
	"context"
	"errors"
	"fmt"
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
	AbsentFile   ServiceFileKind = "absent"
	OwnedFile    ServiceFileKind = "owned"
	ForeignFile  ServiceFileKind = "foreign"
	DeclaredFile ServiceFileKind = "declared"
)

type CommandShape string

const (
	DirectCommand      CommandShape = ""
	WaitForPathCommand CommandShape = "wait4path"
)

type Definition struct {
	CommandShape CommandShape
	Environment  map[string]string
	Executable   string
}

type Observation struct {
	// Launchd.Definition is the loaded registration; drift compares it with Definition.
	Launchd    *LaunchdObservation
	Properties map[string]string
	Info       os.FileInfo
	// Definition is parsed from the service file on disk.
	Definition       Definition
	LoadedDefinition Definition
	Snapshot         *DeclarationSnapshot
	File             ServiceFileKind
	Problem          string
	Data             []byte
	Available        bool
}

func (s DaemonUnit) Name() string { return s.name }
func (s DaemonUnit) Path() string { return s.path }

func (s DaemonUnit) Run(ctx context.Context, verb string) error {
	if runtime.GOOS == "darwin" {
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
	if runtime.GOOS == "darwin" {
		return errors.New("systemd operations are unavailable under launchd")
	}
	_, err := s.command(ctx, 15*time.Second, "daemon-reload")
	return err
}

func (s DaemonUnit) command(ctx context.Context, budget time.Duration, args ...string) (string, error) {
	name := os.Getenv("ALBEDO_SYSTEMCTL")
	if name == "" {
		name = "systemctl"
	}
	ctx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	output, err := exec.CommandContext(ctx, name, append([]string{"--user"}, args...)...).CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, strings.TrimSpace(string(output)))
	}
	return string(output), nil
}

const properties = "LoadState,ActiveState,SubState,MainPID,InvocationID,Job,FragmentPath,DropInPaths,TriggeredBy,ExecStart,ExecCondition,ExecStartPre,ExecStartPost,ExecStop,ExecStopPost,Environment,EnvironmentFiles,KillMode,Restart,RestartUSec,RestartPreventExitStatus,RestartForceExitStatus,NeedDaemonReload,Type,ExitType,RemainAfterExit,KillSignal,SendSIGHUP,SendSIGKILL,FinalKillSignal,TimeoutStopUSec,TimeoutStopFailureMode,StartLimitIntervalUSec,StartLimitBurst,StandardOutput,StandardError,UnitFileState,Result,NRestarts,ExecMainStatus"

func (s DaemonUnit) observe(ctx context.Context) (Observation, error) {
	if runtime.GOOS == "darwin" {
		return s.observeLaunchd(ctx)
	}
	observation := Observation{File: AbsentFile, Properties: map[string]string{}}
	if runtime.GOOS != "linux" {
		return observation, nil
	}
	info, err := os.Lstat(s.path)
	if err == nil {
		observation.Info = info
		observation.File = ForeignFile
		snapshot, readErr := readDeclarationSnapshot(s.path)
		if readErr != nil {
			observation.Problem = readErr.Error()
		} else {
			data := snapshot.data
			observation.Data = bytes.Clone(data)
			if !s.declarative && info.Mode().IsRegular() && bytes.HasPrefix(data, []byte(daemonMarker)) {
				observation.File = OwnedFile
				observation.Definition, err = s.parseDefinition(data)
			} else if s.declarative || info.Mode()&os.ModeSymlink != 0 || len(snapshot.links) > 0 {
				observation.Definition, err = s.parseDeclaration(data)
				if err == nil {
					observation.File = DeclaredFile
					observation.Info = snapshot.info
					observation.Snapshot = snapshot
				}
			}
			if err != nil {
				observation.Problem = err.Error()
			}
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return observation, err
	}
	name := os.Getenv("ALBEDO_SYSTEMCTL")
	if name == "" {
		name = "systemctl"
	}
	if _, err = exec.LookPath(name); (errors.Is(err, exec.ErrNotFound) || errors.Is(err, os.ErrNotExist)) && observation.File == AbsentFile {
		return observation, nil
	}
	if observation.File == AbsentFile && os.Getenv("ALBEDO_SYSTEMCTL") == "" {
		if _, bootErr := os.Stat("/run/systemd/system"); errors.Is(bootErr, os.ErrNotExist) {
			return observation, nil
		}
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
	}
	return observation, nil
}

func (s DaemonUnit) Render(definition Definition) ([]byte, error) {
	if runtime.GOOS == "darwin" {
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
	fmt.Fprintf(&data, "KillMode=process\nRestart=on-failure\nRestartSec=3\nRestartPreventExitStatus=75\nTimeoutStopSec=45\nStandardOutput=%s\nStandardError=%s\n\n[Install]\nWantedBy=default.target\n", strings.ReplaceAll("append:"+filepath.Join(s.home, "daemon.log"), "%", "%%"), strings.ReplaceAll("append:"+filepath.Join(s.home, "daemon.log"), "%", "%%"))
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
	if !bytes.Equal(data, expected) {
		return definition, errors.New("unit contains edits outside the generated service format")
	}
	return definition, nil
}

func (s DaemonUnit) loadedContract(observation Observation) (Definition, string) {
	p := observation.Properties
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
		if p[property.key] != property.value {
			return Definition{}, "unsupported loaded property " + property.key
		}
	}
	if !allowedDaemonDropIns(p["DropInPaths"]) {
		return Definition{}, "unsupported loaded property DropInPaths"
	}
	stopFailureMode := "terminate"
	if p["DropInPaths"] != "" {
		stopFailureMode = "abort"
	}
	if p["TimeoutStopFailureMode"] != stopFailureMode {
		return Definition{}, "unsupported loaded property TimeoutStopFailureMode"
	}
	// Before systemd 250, services always followed the main process.
	if p["ExitType"] != "" && p["ExitType"] != "main" {
		return Definition{}, "unsupported loaded property ExitType"
	}
	if p["RestartPreventExitStatus"] != "75" {
		return Definition{}, "unsupported loaded property RestartPreventExitStatus"
	}
	loaded := Definition{}
	command, ok := strings.CutPrefix(p["ExecStart"], "{ path=")
	if !ok {
		return Definition{}, "unsupported loaded property ExecStart"
	}
	loaded.Executable, _, ok = strings.Cut(command, " ; argv[]=")
	if !ok {
		return Definition{}, "unsupported loaded property ExecStart"
	}
	prefix := "{ path=" + loaded.Executable + " ; argv[]=" + loaded.Executable + " daemon --serve ; "
	if !strings.HasPrefix(p["ExecStart"], prefix) || strings.Count(p["ExecStart"], "{ path=") != 1 {
		return Definition{}, "unsupported loaded property ExecStart"
	}
	environment, err := splitWords(p["Environment"])
	if err != nil {
		return Definition{}, "unrecognized loaded Environment"
	}
	actualEnvironment := make(map[string]string, len(environment))
	for _, entry := range environment {
		key, value, ok := strings.Cut(entry, "=")
		if _, duplicate := actualEnvironment[key]; !ok || duplicate {
			return Definition{}, "unsupported loaded Environment"
		}
		actualEnvironment[key] = value
	}
	loaded.Environment = actualEnvironment
	if _, err = s.Render(loaded); err != nil {
		return Definition{}, "unsupported loaded Environment or executable"
	}
	if observation.File == DeclaredFile && !declarationExecutable(loaded.Executable) {
		return Definition{}, "unsupported loaded declaration executable"
	}
	return loaded, ""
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
		word, err := strconv.Unquote(strings.NewReplacer(`\$`, `$`, "\\`", "`").Replace(input[:end+1]))
		if err != nil {
			return nil, err
		}
		words = append(words, word)
		input = input[end+1:]
	}
	return words, nil
}

func (s DaemonUnit) Publish(data []byte) (os.FileInfo, error) {
	directory := filepath.Dir(s.path)
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nil, err
	}
	file, err := os.CreateTemp(directory, ".albedo-unit-*")
	if err != nil {
		return nil, err
	}
	defer os.Remove(file.Name())
	if err = file.Chmod(0600); err == nil {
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
	if err = os.Rename(file.Name(), s.path); err != nil {
		return nil, err
	}
	dir, err := os.Open(directory)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	if err = dir.Sync(); err != nil {
		return nil, err
	}
	return os.Lstat(s.path)
}

func (s DaemonUnit) Unchanged(info os.FileInfo, data []byte) bool {
	current, err := os.Lstat(s.path)
	if err != nil || !current.Mode().IsRegular() || !os.SameFile(info, current) {
		return false
	}
	bytesNow, err := os.ReadFile(s.path)
	return err == nil && bytes.Equal(data, bytesNow)
}
