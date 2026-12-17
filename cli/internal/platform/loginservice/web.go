package loginservice

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"encoding/xml"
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

func (s Service) Name() string { return s.name }

type WebUnit struct {
	Service

	SavedOptions     []string
	savedEnvironment map[string]string
	// program is the executable a CLI registration starts.
	program  string
	Declared bool
}

// Saved is a value the CLI registration sets in the gateway's environment,
// such as ALBEDO_WEB_DIST, or empty.
func (unit WebUnit) Saved(key string) string { return unit.savedEnvironment[key] }

func (unit WebUnit) Registered() bool { return unit.Declared || unit.SavedOptions != nil }

// NeedsInstall distinguishes a disabled unit after a failed first install.
// An enabled but stopped unit, on the other hand, should stay stopped.
func (unit WebUnit) NeedsInstall(ctx context.Context) (bool, error) {
	if !unit.Registered() || runtime.GOOS != "linux" {
		return !unit.Registered(), nil
	}
	state, err := unit.manager(ctx, "show", unit.Name(), "--property=UnitFileState", "--value")
	return strings.TrimSpace(state) != "enabled", err
}

// FindWebForControl checks a CLI registration before a command changes it:
// no native overrides, and the definition the manager has loaded under its
// name belongs to this home (loadedForHome).
func FindWebForControl(ctx context.Context, home string) (WebUnit, error) {
	unit, err := FindWeb(home)
	if err != nil || unit.Declared || !unit.Registered() {
		return unit, err
	}
	if runtime.GOOS == "linux" {
		dropIns, err := unit.manager(ctx, "show", unit.Name(), "--property=DropInPaths", "--value")
		if err != nil {
			return unit, err
		}
		if !allowedDaemonDropIns(strings.TrimSpace(dropIns)) {
			return unit, fmt.Errorf("%s has externally managed systemd overrides", unit.Name())
		}
	}
	return unit, unit.loadedForHome(ctx)
}

// loadedForHome checks that the manager runs this registration's file for
// this home under its name. The file on disk alone does not decide what a
// stop or start reaches: the manager may have loaded another definition under
// the same name. A launchd job that is not loaded is bootstrapped from the
// file when it starts.
func (unit WebUnit) loadedForHome(ctx context.Context) error {
	invalid := fmt.Errorf("the loaded %s is not the web gateway for %s; remove the other definition or run albedo web install", unit.name, unit.home)
	if runtime.GOOS == "darwin" {
		target := unit.domain + "/" + unit.name
		out, err := unit.manager(ctx, "print", target)
		if exit, ok := errors.AsType[*exec.ExitError](err); ok && exit.ExitCode() == 113 {
			return nil
		}
		if err != nil {
			return err
		}
		fields, err := parseLaunchdFields(out, target)
		if err != nil || !unit.launchdLoadsThis(fields) {
			return invalid
		}
		return nil
	}
	out, err := unit.manager(ctx, "show", unit.name, "--property=LoadState,FragmentPath,Environment")
	if err != nil {
		return err
	}
	if owned, err := unit.systemdLoadsThis(showProperties(out)); err != nil || !owned {
		return cmp.Or(err, invalid)
	}
	return nil
}

// launchdLoadsThis reports whether a launchd job runs this service's file
// for this home.
func (s Service) launchdLoadsThis(fields launchdFields) bool {
	env, err := blockAssignments(fields.blocks["environment"], " => ")
	return err == nil && env["ALBEDO_HOME"] == s.home && fields.scalars["path"] == s.path
}

// systemdLoadsThis reports whether systemd has loaded this service's file for
// this home, from the LoadState, FragmentPath, and Environment properties.
// It returns an error only when the service's own file cannot be read.
func (s Service) systemdLoadsThis(props map[string]string) (bool, error) {
	if props["LoadState"] != "loaded" {
		return false, nil
	}
	expected, err := os.Stat(s.path)
	if err != nil {
		return false, err
	}
	if !sameFilePath(expected, props["FragmentPath"]) {
		return false, nil
	}
	env, err := splitWords(props["Environment"])
	return err == nil && slices.Contains(env, "ALBEDO_HOME="+s.home), nil
}

func sameFilePath(expected os.FileInfo, path string) bool {
	loaded, err := os.Stat(path)
	return err == nil && os.SameFile(expected, loaded)
}

// showProperties reads `systemctl show` output into its properties.
func showProperties(out string) map[string]string {
	props := map[string]string{}
	for line := range strings.SplitSeq(out, "\n") {
		if key, value, ok := strings.Cut(strings.TrimSpace(line), "="); ok {
			props[key] = value
		}
	}
	return props
}

// FindWeb also checks the stable Home Manager name for the default home.
func FindWeb(home string) (WebUnit, error) {
	service, err := For("web", home)
	unit := WebUnit{Service: service}
	if err != nil {
		return unit, err
	}
	info, err := os.Lstat(service.path)
	if err == nil {
		if !info.Mode().IsRegular() {
			return unit, fmt.Errorf("refusing foreign web service file %s", service.path)
		}
		data, readErr := readServiceFile(service.path)
		if readErr != nil {
			return unit, readErr
		}
		var args []string
		args, unit.savedEnvironment = service.parseWebRegistration(data)
		if args == nil {
			return unit, fmt.Errorf("unrecognized web service definition at %s; reconcile it through its owner", service.path)
		}
		unit.program, unit.SavedOptions = args[0], args[4:]
	} else if !errors.Is(err, os.ErrNotExist) {
		return unit, err
	}
	userHome, err := os.UserHomeDir()
	if err != nil || home != filepath.Join(userHome, ".albedo") {
		return unit, err
	}
	external, err := service.declaredWeb()
	if errors.Is(err, os.ErrNotExist) {
		return unit, nil
	}
	if err != nil {
		return unit, err
	}
	if unit.Registered() {
		return unit, fmt.Errorf("both %s and %s are registered; reconcile them before managing the web service", service.Name(), external.Name())
	}
	return WebUnit{Service: external, Declared: true}, nil
}

// declaredWeb finds the native declaration under the stable Home Manager name.
func (s Service) declaredWeb() (Service, error) {
	if runtime.GOOS == "darwin" {
		s.name = "systems.albedo.web"
		s.path = filepath.Join(filepath.Dir(s.path), s.name+".plist")
	} else {
		s.name = "albedo-web.service"
		s.path = filepath.Join(filepath.Dir(s.path), s.name)
	}
	_, err := os.Lstat(s.path)
	return s, err
}

// DeclaredPID checks the loaded declaration before controlling a stable name. The file may
// already describe a different generation than the manager has loaded.
func (s Service) DeclaredPID(ctx context.Context) (int, error) {
	invalid := fmt.Errorf("loaded %s does not match the web gateway for %s; activate its declaration", s.name, s.home)
	if runtime.GOOS == "darwin" {
		return s.declaredLaunchdPID(ctx, invalid)
	}
	return s.declaredSystemdPID(ctx, invalid)
}

func (s Service) declaredLaunchdPID(ctx context.Context, invalid error) (int, error) {
	target := s.domain + "/" + s.name
	out, err := s.manager(ctx, "print", target)
	if err != nil {
		return 0, err
	}
	fields, err := parseLaunchdFields(out, target)
	if err != nil {
		return 0, err
	}
	if !s.launchdLoadsThis(fields) || !isDeclaredLaunchdWebArgs(fields.blocks["arguments"]) {
		return 0, invalid
	}
	if fields.scalars["pid"] == "" {
		return 0, nil
	}
	return strconv.Atoi(fields.scalars["pid"])
}

func isDeclaredLaunchdWebArgs(args []string) bool {
	direct := len(args) >= 3 && filepath.Base(args[0]) == "albedo-web" && args[1] == "--foreground" && args[2] == "--service"
	// Home Manager waits for the Nix store before execing the declared binary.
	wrapped := len(args) == 3 && args[0] == "/bin/sh" && args[1] == "-c" && strings.HasPrefix(args[2], "/bin/wait4path /nix/store && exec /nix/store/") && strings.Contains(args[2], "/bin/albedo-web --foreground --service ")
	return direct || wrapped
}

func (s Service) declaredSystemdPID(ctx context.Context, invalid error) (int, error) {
	out, err := s.manager(ctx, "show", s.name, "--property=MainPID,FragmentPath,LoadState,NeedDaemonReload,ExecStart,Environment")
	if err != nil {
		return 0, err
	}
	props := showProperties(out)
	if props["NeedDaemonReload"] != "no" {
		return 0, invalid
	}
	if owned, err := s.systemdLoadsThis(props); err != nil || !owned {
		return 0, cmp.Or(err, invalid)
	}
	if !isDeclaredSystemdWebExecStart(props["ExecStart"]) {
		return 0, invalid
	}
	return strconv.Atoi(props["MainPID"])
}

func isDeclaredSystemdWebExecStart(raw string) bool {
	command, _ := strings.CutPrefix(raw, "{ path=")
	executable, args, ok := strings.Cut(command, " ; argv[]=")
	return ok && strings.Count(command, "argv[]=") == 1 && filepath.Base(executable) == "albedo-web" && strings.HasPrefix(args, executable+" --foreground --service ")
}

func (s Service) StartDeclared(ctx context.Context) error {
	if runtime.GOOS == "darwin" {
		_, err := s.manager(ctx, "kickstart", s.domain+"/"+s.name)
		return err
	}
	return s.Start(ctx)
}

// State asks the native manager separately from testing the listener's readiness.
func (s Service) State(ctx context.Context) (string, error) {
	if runtime.GOOS == "darwin" {
		target := s.domain + "/" + s.name
		out, err := s.manager(ctx, "print", target)
		if exit, ok := errors.AsType[*exec.ExitError](err); ok && exit.ExitCode() == 113 {
			return "unloaded", nil
		}
		if err != nil {
			return "", err
		}
		fields, err := parseLaunchdFields(out, target)
		if err != nil {
			return "", err
		}
		return fields.scalars["state"], nil
	}
	out, err := s.manager(ctx, "show", s.name, "--property=ActiveState", "--value")
	return strings.TrimSpace(out), err
}

// StartsThisInstallation reports whether the CLI registration starts the same
// installation as this process, so restarting it runs this build.
func (unit WebUnit) StartsThisInstallation() bool {
	if unit.program == "" {
		return false
	}
	current, err := Executable()
	return err == nil && sameProgram(current, unit.program)
}

// LoadedStartsThisInstallation reports whether a restart through the service
// manager would start this installation. systemd keeps the definition it
// loaded until a daemon-reload, so a refresh whose reload failed leaves it
// starting the old program although the file names the new one. When the
// manager reports the file changed, this reloads it first. launchd reads the
// file when the service is bootstrapped, which Stop and Start do, so there
// the file decides.
func (unit WebUnit) LoadedStartsThisInstallation(ctx context.Context) (bool, error) {
	if !unit.StartsThisInstallation() {
		return false, nil
	}
	if runtime.GOOS != "linux" {
		return true, nil
	}
	for attempt := 0; ; attempt++ {
		out, err := unit.manager(ctx, "show", unit.Name(), "--property=NeedDaemonReload,LoadState")
		if err != nil {
			return false, err
		}
		stale, loaded, err := loadedState(out)
		if err != nil {
			return false, fmt.Errorf("%s: %w", unit.Name(), err)
		}
		if !stale {
			// A unit the manager has not loaded is read from the file when it
			// starts.
			if !loaded {
				return true, nil
			}
			program, loadErr := unit.loadedProgram(ctx)
			if loadErr != nil {
				return false, loadErr
			}
			return program != "" && sameProgram(program, unit.program), nil
		}
		if attempt > 0 {
			return false, nil
		}
		if _, err = unit.manager(ctx, "daemon-reload"); err != nil {
			return false, err
		}
	}
}

// loadedState reads systemctl show output for NeedDaemonReload and LoadState:
// whether the file changed since the manager loaded it, and whether the
// manager holds a loaded definition at all. Only "not-found" (no definition)
// and "stub" (not loaded yet) say the manager holds none, so starting reads
// the file. Any other state, such as "masked", "merged", "bad-setting", or
// "error", and a missing or unknown one, is an error: the loaded program
// cannot be checked, so a restart is refused.
func loadedState(out string) (stale, loaded bool, err error) {
	state, reported := "", false
	for line := range strings.SplitSeq(out, "\n") {
		key, value, _ := strings.Cut(strings.TrimSpace(line), "=")
		switch key {
		case "NeedDaemonReload":
			stale = value == "yes"
		case "LoadState":
			state, reported = value, true
		}
	}
	switch {
	case state == "loaded":
		return stale, true, nil
	case state == "not-found" || state == "stub":
		return stale, false, nil
	case !reported:
		return false, false, errors.New("systemd did not report LoadState")
	default:
		return false, false, fmt.Errorf("systemd reported LoadState=%q", state)
	}
}

// loadedProgram returns the program of the one command in the unit's loaded
// ExecStart, or nothing when the definition starts another number of
// commands. systemctl show prints ExecStart as text that does not quote its
// fields, so a path containing " ; argv[]=" reads as another program. This
// reads the property as JSON through busctl, which needs systemd 240 or later
// and the user's session bus. The package hook release/packages/restart-web.sh
// reads it the same way.
func (unit WebUnit) loadedProgram(ctx context.Context) (string, error) {
	const manager = "org.freedesktop.systemd1"
	var object struct {
		Data []string `json:"data"`
	}
	out, err := busctl(ctx, "call", manager, "/org/freedesktop/systemd1", manager+".Manager", "GetUnit", "s", unit.Name())
	if err != nil {
		return "", err
	}
	if err = json.Unmarshal([]byte(out), &object); err != nil || len(object.Data) != 1 {
		return "", fmt.Errorf("busctl returned no object for %s", unit.Name())
	}
	out, err = busctl(ctx, "get-property", manager, object.Data[0], manager+".Service", "ExecStart")
	if err != nil {
		return "", err
	}
	var property struct {
		Data [][]json.RawMessage `json:"data"`
	}
	if err = json.Unmarshal([]byte(out), &property); err != nil {
		return "", fmt.Errorf("busctl returned an unreadable ExecStart for %s: %w", unit.Name(), err)
	}
	if len(property.Data) != 1 || len(property.Data[0]) == 0 {
		return "", nil
	}
	var program string
	if err := json.Unmarshal(property.Data[0][0], &program); err != nil {
		return "", fmt.Errorf("busctl returned an unreadable ExecStart for %s: %w", unit.Name(), err)
	}
	return program, nil
}

// busctl runs one `busctl --user --json=short` command against the user's
// session bus. ALBEDO_BUSCTL names another program for tests.
func busctl(ctx context.Context, args ...string) (string, error) {
	name := "busctl"
	if value := os.Getenv("ALBEDO_BUSCTL"); value != "" {
		name = value
	}
	args = append([]string{"--user", "--json=short"}, args...)
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	command := serviceCommand(ctx, name, args...)
	var stderr strings.Builder
	command.Stderr = &stderr
	output, err := command.Output()
	if err != nil {
		return "", fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, strings.TrimSpace(stderr.String()))
	}
	return string(output), nil
}

func sameProgram(a, b string) bool {
	left, err := filepath.EvalSymlinks(a)
	if err != nil {
		return false
	}
	right, err := filepath.EvalSymlinks(b)
	return err == nil && left == right
}

// Only a definition produced for this home can be refreshed or removed, and
// its full command line is returned. Older --save registrations used a
// different restart policy and unordered env.
func (s Service) parseWebRegistration(data []byte) ([]string, map[string]string) {
	var args, environment []string
	var ok bool
	if runtime.GOOS == "darwin" {
		args, environment, ok = parseLaunchdWebRegistration(data)
	} else {
		args, environment, ok = parseSystemdWebRegistration(data)
	}
	if !ok {
		return nil, nil
	}
	saved, ok := parseWebRegistrationEnvironment(environment)
	if !ok {
		return nil, nil
	}
	if len(args) < 7 || !filepath.IsAbs(args[0]) || !slices.Equal(args[1:6], []string{"web", "--foreground", "--service", "--no-open", "--port"}) || !slices.Contains(environment, "ALBEDO_HOME="+s.home) {
		return nil, nil
	}
	if bytes.Equal(data, s.renderRegistration(args, environment, false)) || bytes.Equal(data, s.renderRegistration(args, environment, true)) {
		return args, saved
	}
	return nil, nil
}

func parseLaunchdWebRegistration(data []byte) ([]string, []string, bool) {
	var plist struct {
		Args         []string `xml:"dict>array>string"`
		Dictionaries []struct {
			Keys   []string `xml:"key"`
			Values []string `xml:"string"`
		} `xml:"dict>dict"`
	}
	if xml.Unmarshal(data, &plist) != nil || len(plist.Dictionaries) == 0 {
		return nil, nil, false
	}
	env := plist.Dictionaries[0]
	if len(env.Keys) != len(env.Values) {
		return nil, nil, false
	}
	environment := make([]string, 0, len(env.Keys))
	for i, key := range env.Keys {
		environment = append(environment, key+"="+env.Values[i])
	}
	return plist.Args, environment, true
}

func parseSystemdWebRegistration(data []byte) ([]string, []string, bool) {
	var args, environment []string
	for line := range strings.SplitSeq(string(data), "\n") {
		if raw, ok := strings.CutPrefix(line, "ExecStart="); ok {
			var err error
			args, err = splitWords(strings.NewReplacer("%%", "%", "$$", "$").Replace(raw))
			if err != nil {
				return nil, nil, false
			}
		}
		if raw, ok := strings.CutPrefix(line, "Environment="); ok {
			value, err := strconv.Unquote(strings.ReplaceAll(raw, "%%", "%"))
			if err != nil {
				return nil, nil, false
			}
			environment = append(environment, value)
		}
	}
	return args, environment, true
}

func parseWebRegistrationEnvironment(environment []string) (map[string]string, bool) {
	saved := make(map[string]string, len(environment))
	for _, entry := range environment {
		key, value, ok := strings.Cut(entry, "=")
		_, duplicate := saved[key]
		if !ok || duplicate || !slices.Contains([]string{"PATH", "ALBEDO_HOME", "ALBEDO_ROOT", "ALBEDO_DAEMON", "ALBEDO_WEB_DIST"}, key) {
			return nil, false
		}
		saved[key] = value
	}
	return saved, true
}
