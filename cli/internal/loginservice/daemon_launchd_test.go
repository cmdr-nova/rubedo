package loginservice

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// Hostile launchd output cannot be produced reliably through daemon E2E. These
// tests run the parser and command boundary over native macOS 27.2 captures
// (testdata/launchd/README.md) and targeted edits of them.

var fixtureUnit = DaemonUnit{
	path: "/Users/fixture/Library/LaunchAgents/systems.albedo.daemon-fixture.plist",
	name: "systems.albedo.daemon-fixture",
	home: "/tmp/fixture home % $",
}

func nativeCapture(t *testing.T, name string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata/launchd", name+".txt"))
	if err != nil {
		t.Fatal(err)
	}
	return strings.NewReplacer("@UID@", strconv.Itoa(os.Getuid()), "@LABEL@", fixtureUnit.name,
		"@PATH@", fixtureUnit.path, "@HOME@", fixtureUnit.home, "@LOG@", fixtureUnit.home+"/daemon.log",
		"@PROGRAM@", "/opt/albedo/bin/albedo").Replace(string(data))
}

func TestLaunchdParsesNativeLifecycleStates(t *testing.T) {
	idle, err := fixtureUnit.parseLaunchd(nativeCapture(t, "idle"))
	if err != nil || idle.State != "not running" || idle.PID != 0 || idle.ExitCode == nil || *idle.ExitCode != 0 {
		t.Fatalf("idle: %+v %v", idle, err)
	}
	running, err := fixtureUnit.parseLaunchd(nativeCapture(t, "running"))
	if err != nil || running.State != "running" || running.PID != 47506 || !running.NeverExited {
		t.Fatalf("running: %+v %v", running, err)
	}
	// Captured on the same host during a bootstrap: the instant before exec.
	spawning, err := fixtureUnit.parseLaunchd(strings.Replace(nativeCapture(t, "running"), "state = running", "state = xpcproxy", 1))
	if err != nil || spawning.State != "xpcproxy" || spawning.PID != 47506 {
		t.Fatalf("spawning: %+v %v", spawning, err)
	}
	for _, history := range []struct {
		name, field string
		signal      bool
	}{
		{"retry", "last exit code = 75: EX_TEMPFAIL", false},
		{"signal", "last terminating signal = Killed: 9", true},
	} {
		input := strings.Replace(nativeCapture(t, "idle"), "state = not running", "state = spawn scheduled", 1)
		input = strings.Replace(input, "last exit code = 0", history.field, 1)
		job, err := fixtureUnit.parseLaunchd(input)
		if err != nil || job.State != "spawn scheduled" || (history.signal && (job.Signal == nil || *job.Signal != 9)) || (!history.signal && (job.ExitCode == nil || *job.ExitCode != 75)) {
			t.Fatalf("%s: %+v %v", history.name, job, err)
		}
	}
}

func TestLaunchdRejectsAutomaticRestartTriggers(t *testing.T) {
	base := nativeCapture(t, "idle")
	semaphore := "\tsemaphores = {\n\t\tsuccessful exit => 0\n\t}\n"
	for name, input := range map[string]string{
		"timer":                  strings.Replace(base, "\tminimum runtime = 10", "\trun interval = 2 seconds\n\tminimum runtime = 10", 1),
		"path trigger":           strings.Replace(base, "\tminimum runtime = 10", nativeCapture(t, "path-trigger")+"\tminimum runtime = 10", 1),
		"keepalive":              strings.Replace(base, "properties = runatload | abandon process group | inferred program", "properties = runatload | keepalive | abandon process group | inferred program", 1),
		"missing exit condition": strings.Replace(base, semaphore, "", 1),
		"extra condition":        strings.Replace(base, "successful exit => 0", "successful exit => 0\n\t\tafter crash => 1", 1),
		"wrong exit condition":   strings.Replace(base, "successful exit => 0", "successful exit => 1", 1),
		"crash only":             strings.Replace(base, "successful exit => 0", "after crash => 1", 1),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := fixtureUnit.parseLaunchd(input); err == nil {
				t.Fatal("automatic restart trigger accepted")
			}
		})
	}
}

func TestLaunchdEnvironmentErrorDoesNotExposeValue(t *testing.T) {
	input := strings.Replace(nativeCapture(t, "idle"), "OSLogRateLimit => 64", "ERL_FLAGS => secret\n\t\tOSLogRateLimit => 64", 1)
	_, err := fixtureUnit.parseLaunchd(input)
	if err == nil || !strings.Contains(err.Error(), "ERL_FLAGS") || strings.Contains(err.Error(), "secret") {
		t.Fatalf("environment diagnostic: %v", err)
	}
}

func TestLaunchdRejectsMalformedOrContradictoryOutput(t *testing.T) {
	base := nativeCapture(t, "idle")
	running := nativeCapture(t, "running")
	edit := func(input, old, replacement string) string {
		if !strings.Contains(input, old) {
			t.Fatalf("fixture lacks %q", old)
		}
		return strings.Replace(input, old, replacement, 1)
	}
	for name, input := range map[string]string{
		"truncated":               strings.TrimSuffix(base, "}\n"),
		"trailing text":           base + "extra\n",
		"duplicate scalar":        edit(base, "\tstate = not running", "\tstate = not running\n\tstate = running"),
		"duplicate block":         edit(base, "\tsemaphores = {", "\tsemaphores = {\n\t\tsuccessful exit => 0\n\t}\n\tsemaphores = {"),
		"duplicate block entry":   edit(base, "\t\tsuccessful exit => 0", "\t\tsuccessful exit => 0\n\t\tsuccessful exit => 0"),
		"nested coalition state":  edit(base, "\t\ttype = resource", "\t\ttype = resource\n\t\tstate = {"),
		"injected environment":    edit(base, "\t\tOSLogRateLimit => 64", "\t\tERL_FLAGS => secret\n\t\tOSLogRateLimit => 64"),
		"inherited injection":     edit(base, "\t\tSSH_AUTH_SOCK", "\t\tDYLD_INSERT_LIBRARIES => x\n\t\tSSH_AUTH_SOCK"),
		"unknown state":           edit(base, "state = not running", "state = waiting"),
		"running without pid":     edit(base, "state = not running", "state = running"),
		"not running with pid":    edit(running, "state = running", "state = not running"),
		"pid overflow":            edit(running, "pid = 47506", "pid = 2147483648"),
		"pid without runs":        edit(running, "runs = 1", "runs = 0"),
		"signed runs":             edit(base, "runs = 1", "runs = +1"),
		"exit code past 255":      edit(base, "last exit code = 0", "last exit code = 256"),
		"signal past 31":          edit(base, "last exit code = 0", "last terminating signal = Unknown: 32"),
		"exit and signal":         edit(base, "last exit code = 0", "last exit code = 0\n\tlast terminating signal = Killed: 9"),
		"suspended start":         edit(base, "\truns = 1", "\tstarted suspended = 1\n\truns = 1"),
		"other uid domain":        edit(base, "\tdomain = gui/", "\tdomain = gui/9"),
		"arguments past contract": edit(base, "\t\t--serve", "\t\t--serve\n\t\t--debug"),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := fixtureUnit.parseLaunchd(input); err == nil {
				t.Fatal("unsafe manager output accepted")
			}
		})
	}
}

func TestLaunchdDisabledList(t *testing.T) {
	data, err := os.ReadFile("testdata/launchd/disabled.txt")
	if err != nil {
		t.Fatal(err)
	}
	native := string(data)
	if disabled, err := parseDisabled(native, fixtureUnit.name); err != nil || disabled {
		t.Fatalf("absent label: %v %v", disabled, err)
	}
	if disabled, err := parseDisabled(native, "fixture.enabled"); err != nil || disabled {
		t.Fatalf("enabled label: %v %v", disabled, err)
	}
	if disabled, err := parseDisabled(native, "fixture.disabled"); err != nil || !disabled {
		t.Fatalf("disabled label: %v %v", disabled, err)
	}
	for _, input := range []string{
		"disabled services = {\n\"ours\" => enabled\n\"ours\" => enabled\n}",
		"disabled services = {\n\"ours\" => true\n}",
		"disabled services = {\n\"ours\" => enabled",
	} {
		if _, err := parseDisabled(input, "ours"); err == nil {
			t.Fatalf("malformed disabled list accepted: %q", input)
		}
	}
}

// fakeLaunchctl answers print with the given exit status and output streams.
func fakeLaunchctl(t *testing.T, status int, stdout, stderr string) {
	t.Helper()
	directory := t.TempDir()
	for name, content := range map[string]string{"stdout": stdout, "stderr": stderr} {
		if err := os.WriteFile(filepath.Join(directory, name), []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
	script := fmt.Sprintf("#!/bin/sh\nif [ \"$1\" = print-disabled ]; then printf 'disabled services = {\\n}\\n'; exit 0; fi\ncat %q\ncat %q >&2\nexit %d\n", filepath.Join(directory, "stdout"), filepath.Join(directory, "stderr"), status)
	path := filepath.Join(directory, "launchctl")
	if err := os.WriteFile(path, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ALBEDO_LAUNCHCTL", path)
}

func TestLaunchdPrintFailuresProveAbsenceOnlyExactly(t *testing.T) {
	uid := os.Getuid()
	serviceAbsent := fmt.Sprintf("Bad request.\nCould not find service %q in domain for user gui: %d\n", "systems.albedo.daemon-fixture", uid)
	domainAbsent := fmt.Sprintf("Bad request.\nCould not find domain for user gui: %d\n", uid)
	for _, test := range []struct {
		name, stdout, stderr string
		status               int
		file, absent, domain bool
	}{
		{name: "service absent", status: 113, stderr: serviceAbsent, absent: true},
		{name: "service absent without prefix", status: 113, stderr: strings.TrimPrefix(serviceAbsent, "Bad request.\n"), absent: true},
		{name: "other label", status: 113, stderr: strings.Replace(serviceAbsent, "fixture", "other", 1)},
		{name: "other uid", status: 113, stderr: strings.Replace(serviceAbsent, strconv.Itoa(uid)+"\n", strconv.Itoa(uid+1)+"\n", 1)},
		{name: "absence diagnostic on stdout", status: 113, stdout: serviceAbsent},
		{name: "absence text under another status", status: 1, stderr: serviceAbsent},
		{name: "domain absent", status: 112, stderr: domainAbsent, domain: true},
		{name: "domain absent beside file", status: 112, stderr: domainAbsent, file: true},
		{name: "domain absent for another uid", status: 112, stderr: strings.Replace(domainAbsent, strconv.Itoa(uid)+"\n", strconv.Itoa(uid+1)+"\n", 1)},
		{name: "unsupported domain", status: 125, stderr: "Could not print domain: 125: Domain does not support specified action\n"},
		{name: "oversized output", status: 113, stdout: strings.Repeat("a", 1<<20+1)},
	} {
		t.Run(test.name, func(t *testing.T) {
			unit := fixtureUnit
			unit.path = filepath.Join(t.TempDir(), "agent.plist")
			if test.file {
				if err := os.WriteFile(unit.path, []byte("foreign"), 0600); err != nil {
					t.Fatal(err)
				}
			}
			fakeLaunchctl(t, test.status, test.stdout, test.stderr)
			observation, err := unit.observeLaunchd(context.Background())
			proven := test.absent || test.domain
			if proven != (err == nil) {
				t.Fatalf("error %v, want proven=%v", err, proven)
			}
			if proven && (observation.Launchd.Loaded || observation.Launchd.DomainAbsent != test.domain || observation.Available != test.absent) {
				t.Fatalf("observation %+v", observation.Launchd)
			}
		})
	}
}

func TestLaunchdMissingManagerPreservesOnlyFileFreeStandalone(t *testing.T) {
	unit := fixtureUnit
	unit.path = filepath.Join(t.TempDir(), "agent.plist")
	t.Setenv("ALBEDO_LAUNCHCTL", filepath.Join(t.TempDir(), "no-launchctl"))
	if observation, err := unit.observeLaunchd(context.Background()); err != nil || observation.Available || observation.Launchd.Loaded {
		t.Fatalf("missing manager without file: %+v %v", observation, err)
	}
	if err := os.WriteFile(unit.path, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := unit.observeLaunchd(context.Background()); err == nil {
		t.Fatal("missing manager beside a file permitted standalone")
	}
}

func TestLaunchdFileOwnership(t *testing.T) {
	unit := fixtureUnit
	unit.home = "/tmp/home <&%$ é"
	unit.path = filepath.Join(t.TempDir(), "agent.plist")
	definition := Definition{Executable: "/tmp/cli <&%$", Environment: map[string]string{"ALBEDO_HOME": unit.home, "PATH": "/bin"}}
	data, err := unit.renderLaunchd(definition)
	if err != nil {
		t.Fatal(err)
	}
	if parsed, parseErr := unit.parseLaunchdDefinition(data); parseErr != nil || parsed.Executable != definition.Executable {
		t.Fatalf("generated plist not owned: %+v %v", parsed, parseErr)
	}
	for name, edited := range map[string]string{
		"duplicate key": strings.Replace(string(data), "<key>RunAtLoad</key>", "<key>RunAtLoad</key><true/><key>RunAtLoad</key>", 1),
		"extra key":     strings.Replace(string(data), "<key>RunAtLoad</key>", "<key>StartInterval</key><integer>1</integer><key>RunAtLoad</key>", 1),
		"no marker":     strings.Replace(string(data), "<!-- albedo daemon service v1 -->\n", "", 1),
	} {
		if _, parseErr := unit.parseLaunchdDefinition([]byte(edited)); parseErr == nil {
			t.Fatalf("%s accepted", name)
		}
	}
	for _, value := range []string{"/bin\n/injected"} {
		definition.Environment["PATH"] = value
		if _, err = unit.renderLaunchd(definition); err == nil {
			t.Fatalf("ambiguous value %q accepted", value)
		}
	}
	definition.Environment["PATH"] = ""
	if _, err = unit.renderLaunchd(definition); err == nil {
		t.Fatal("missing PATH accepted")
	}
	fakeLaunchctl(t, 113, "", fmt.Sprintf("Could not find service %q in domain for user gui: %d\n", unit.name, os.Getuid()))
	target := filepath.Join(t.TempDir(), "target.plist")
	if err = os.WriteFile(target, data, 0600); err != nil {
		t.Fatal(err)
	}
	if err = os.Symlink(target, unit.path); err != nil {
		t.Fatal(err)
	}
	if observation, observeErr := unit.observeLaunchd(context.Background()); observeErr != nil || observation.File == OwnedFile || observation.Problem == "" {
		t.Fatalf("symlinked plist claimed: %+v %v", observation, observeErr)
	}
}

func TestLaunchdDeclarationRejectsHiddenXMLConfiguration(t *testing.T) {
	definition := Definition{Executable: "/opt/albedo/bin/albedo", Environment: map[string]string{"ALBEDO_HOME": fixtureUnit.home, "PATH": "/bin"}}
	generated, err := fixtureUnit.renderLaunchd(definition)
	if err != nil {
		t.Fatal(err)
	}
	base := strings.Replace(string(generated), "<!-- albedo daemon service v1 -->\n", "", 1)
	if _, err := fixtureUnit.parseLaunchdDeclaration([]byte(base)); err != nil {
		t.Fatal(err)
	}
	normalDeclaration := strings.Replace(base, `<?xml version="1.0" encoding="UTF-8"?>`, "<?xml version='1.0'?>", 1)
	if _, err := fixtureUnit.parseLaunchdDeclaration([]byte(normalDeclaration)); err != nil {
		t.Fatalf("normal XML declaration: %v", err)
	}
	for name, input := range map[string]string{
		"duplicate nested key":  strings.Replace(base, "<key>SuccessfulExit</key>", "<key>SuccessfulExit</key><false/><key>SuccessfulExit</key>", 1),
		"extra trigger":         strings.Replace(base, "<key>RunAtLoad</key>", "<key>StartInterval</key><integer>1</integer><key>RunAtLoad</key>", 1),
		"wrong boolean type":    strings.Replace(base, "<true/>", "<string>true</string>", 1),
		"wrong timeout type":    strings.Replace(base, "<integer>45</integer>", "<string>45</string>", 1),
		"namespaced root":       strings.Replace(base, `<plist version="1.0">`, `<plist xmlns="urn:other" version="1.0">`, 1),
		"element attribute":     strings.Replace(base, "<array>", `<array extra="yes">`, 1),
		"nested scalar element": strings.Replace(base, "<string>daemon</string>", "<string><string>daemon</string></string>", 1),
		"second document":       base + base,
		"trailing content":      base + "extra",
		"custom DTD":            strings.Replace(base, `<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">`, `<!DOCTYPE plist [<!ENTITY custom "value">]>`, 1),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := fixtureUnit.parseLaunchdDeclaration([]byte(input)); err == nil {
				t.Fatal("unsupported plist accepted")
			}
		})
	}
}

func TestLaunchdLiteralWrapperAndLoadedShape(t *testing.T) {
	command := `/bin/wait4path /nix/store && exec '/opt/a b/it'\''s/bin/albedo' daemon --serve`
	executable, shape, err := decodeLaunchdArguments([]string{"/bin/sh", "-c", command})
	if err != nil || executable != "/opt/a b/it's/bin/albedo" || shape != "wait4path" {
		t.Fatalf("literal wrapper: %q %q %v", executable, shape, err)
	}
	for _, invalid := range []string{
		`/bin/wait4path /nix/store && exec "/opt/$PACKAGE/bin/albedo" daemon --serve`,
		`/bin/wait4path /nix/store && exec /opt/*/bin/albedo daemon --serve`,
		`/bin/wait4path /nix/store && exec /opt/albedo/bin/albedo daemon --serve; touch /tmp/injected`,
		`/bin/wait4path /nix/store && exec '/opt/albedo/bin/albedo' daemon --serve`,
		`/bin/wait4path /nix/store && exec $(which albedo) daemon --serve`,
	} {
		if _, _, decodeErr := decodeLaunchdArguments([]string{"/bin/sh", "-c", invalid}); decodeErr == nil {
			t.Fatalf("nonliteral or noncanonical wrapper accepted: %s", invalid)
		}
	}
	base := nativeCapture(t, "idle")
	wrapped := strings.Replace(base, "program = /opt/albedo/bin/albedo", "program = /bin/sh", 1)
	wrapped = strings.Replace(wrapped, "\t\t/opt/albedo/bin/albedo\n\t\tdaemon\n\t\t--serve", "\t\t/bin/sh\n\t\t-c\n\t\t"+command, 1)
	job, err := fixtureUnit.parseLaunchd(wrapped)
	if err != nil || job.Definition.Executable != executable || job.Definition.CommandShape != shape {
		t.Fatalf("loaded wrapper: %+v %v", job, err)
	}
}

func TestLaunchdObservedShellDiagnostics(t *testing.T) {
	base := nativeCapture(t, "idle")
	// Narrow insertion from fallarbor-existing-agents.txt, preserving canonical lifecycle data.
	lwcr := `	LWCR = {
		"reqs" => {
			"signing-identifier" => "com.apple.sh"
			"validation-category" => 1
		}
		"vers" => 1
		"comp" => 1
		"ccat" => 0
	}
`
	insert := func(text string) string {
		return strings.Replace(base, "\tminimum runtime = 10", text+"\tminimum runtime = 10", 1)
	}
	for _, test := range []struct {
		name     string
		input    string
		accepted bool
	}{
		{"exited job", insert("\tjob state = exited\n"), true},
		{"shell requirement", insert(lwcr), true},
		{"requirement properties", strings.Replace(base, "properties = runatload", "properties = managed LWCR | has LWCR | runatload", 1), true},
		{"running shell", insert(lwcr + "\tjob state = running\n"), true},
		{"unknown job state", insert("\tjob state = unknown\n"), false},
		{"unknown requirement category", insert(strings.Replace(lwcr, `"ccat" => 0`, `"ccat" => 1`, 1)), false},
		{"duplicate requirement version", insert(strings.Replace(lwcr, `"vers" => 1`, `"vers" => 1`+"\n\t\t\"vers\" => 1", 1)), false},
		{"unknown signing identity", insert(strings.Replace(lwcr, `"signing-identifier" => "com.apple.sh"`, `"signing-identifier" => "other"`, 1)), false},
		{"duplicate requirement property", strings.Replace(base, "properties = runatload", "properties = has LWCR | has LWCR | runatload", 1), false},
	} {
		t.Run(test.name, func(t *testing.T) {
			_, err := fixtureUnit.parseLaunchd(test.input)
			if (err == nil) != test.accepted {
				t.Fatalf("accepted=%t: %v", test.accepted, err)
			}
		})
	}
}

func TestLaunchdHomeManagerDeclarationDoesNotGrantOwnership(t *testing.T) {
	data, err := os.ReadFile("testdata/home-manager/daemon.plist")
	if err != nil {
		t.Fatal(err)
	}
	unit := fixtureUnit
	unit.path = filepath.Join(t.TempDir(), "agent.plist")
	source := strings.NewReplacer("@HOME@", xmlText(unit.home), "@LABEL@", unit.name, "@PATH@", "/usr/bin:/bin", "@EXECUTABLE@", "/opt/albedo/bin/albedo").Replace(string(data))
	definition, err := unit.parseLaunchdDeclaration([]byte(source))
	if err != nil || definition.CommandShape != WaitForPathCommand || definition.Executable != "/opt/albedo/bin/albedo" {
		t.Fatalf("actual HM rendering: %+v %v", definition, err)
	}
	if _, parseErr := unit.parseLaunchdDefinition([]byte(source)); parseErr == nil {
		t.Fatal("HM plist acquired file ownership")
	}
	if err = os.WriteFile(unit.path, []byte(source), 0600); err != nil {
		t.Fatal(err)
	}
	// Loading is the declaration owner's job; observation alone does not bootstrap.
	fakeLaunchctl(t, 113, "", fmt.Sprintf("Could not find service %q in domain for user gui: %d\n", unit.name, os.Getuid()))
	observation, err := unit.observeLaunchd(context.Background())
	if err != nil || observation.File != DeclaredFile || observation.Snapshot == nil || !unit.DeclarationUnchanged(observation.Snapshot) {
		t.Fatalf("external observation: %+v %v", observation, err)
	}
	replacement := unit.path + ".replacement"
	if err = os.WriteFile(replacement, []byte(source), 0600); err != nil {
		t.Fatal(err)
	}
	if err = os.Rename(replacement, unit.path); err != nil {
		t.Fatal(err)
	}
	if unit.DeclarationUnchanged(observation.Snapshot) {
		t.Fatal("same-content external replacement escaped snapshot check")
	}
	loaded := strings.ReplaceAll(nativeCapture(t, "idle"), fixtureUnit.path, unit.path)
	loaded = strings.ReplaceAll(loaded, "/opt/albedo/bin/albedo", "/opt/other-command")
	fakeLaunchctl(t, 0, loaded, "")
	observation, err = unit.observeLaunchd(context.Background())
	if err != nil || observation.Problem != "unsupported loaded declaration executable" {
		t.Fatalf("loaded external executable escaped declaration contract: %+v %v", observation, err)
	}
}
