package loginservice

import (
	"bytes"
	"runtime"
	"testing"
)

// systemd must not restart a daemon that refused its home: a restart fails the
// same way. Units written before the newer-storage refusal stay owned, so
// albedo daemon install can rewrite them rather than calling them foreign.
func TestDaemonUnitDoesNotRestartARefusal(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("systemd unit format")
	}
	t.Setenv("HOME", t.TempDir())
	t.Setenv("XDG_CONFIG_HOME", "")
	home := t.TempDir()
	unit, err := ForDaemon(home)
	if err != nil {
		t.Fatal(err)
	}
	definition := Definition{Executable: "/opt/albedo/bin/albedo", Environment: map[string]string{"ALBEDO_HOME": home}}
	current, err := unit.Render(definition)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(current, []byte("\nRestartPreventExitStatus=75 78\n")) {
		t.Fatalf("unit does not exempt both refusals:\n%s", current)
	}
	former := bytes.Replace(current, []byte("RestartPreventExitStatus=75 78"), []byte("RestartPreventExitStatus=75"), 1)
	edited := bytes.Replace(current, []byte("RestartPreventExitStatus=75 78"), []byte("RestartPreventExitStatus=75 1"), 1)
	for _, file := range []struct {
		name  string
		data  []byte
		owned bool
	}{
		{"current", current, true},
		{"former", former, true},
		{"edited", edited, false},
	} {
		parsed, err := unit.parseDefinition(file.data)
		if (err == nil) != file.owned {
			t.Fatalf("%s unit: owned=%v, err=%v", file.name, file.owned, err)
		}
		if file.owned && parsed.Executable != definition.Executable {
			t.Fatalf("%s unit: executable %q", file.name, parsed.Executable)
		}
	}

	loaded := Observation{Properties: map[string]string{
		"FragmentPath":           unit.path,
		"Type":                   "exec",
		"RemainAfterExit":        "no",
		"KillMode":               "process",
		"Restart":                "on-failure",
		"KillSignal":             "15",
		"SendSIGHUP":             "no",
		"SendSIGKILL":            "yes",
		"FinalKillSignal":        "9",
		"TimeoutStopUSec":        "45s",
		"RestartUSec":            "3s",
		"StartLimitIntervalUSec": "1min",
		"StartLimitBurst":        "5",
		"StandardOutput":         "append",
		"StandardError":          "append",
		"TimeoutStopFailureMode": "terminate",
		"ExecStart":              "{ path=/opt/albedo/bin/albedo ; argv[]=/opt/albedo/bin/albedo daemon --serve ; ignore_errors=no }",
		"Environment":            "ALBEDO_HOME=" + home,
	}}
	for exempt, accepted := range map[string]bool{"75 78": true, "75": true, "78": false, "": false} {
		loaded.Properties["RestartPreventExitStatus"] = exempt
		_, problem := unit.loadedContract(loaded)
		if (problem == "") != accepted {
			t.Fatalf("loaded RestartPreventExitStatus=%q: accepted=%v, problem=%q", exempt, accepted, problem)
		}
	}
}

func TestExitReasonNamesOnlyRefusals(t *testing.T) {
	for status, want := range map[int]string{
		ExitHomeInUse:    "home in use",
		ExitNewerStorage: "home upgraded by a newer albedo",
		1:                "",
		0:                "",
	} {
		if got := ExitReason(status); got != want {
			t.Fatalf("ExitReason(%d) = %q, want %q", status, got, want)
		}
	}
}
