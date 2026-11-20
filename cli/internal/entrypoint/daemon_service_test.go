//go:build linux

// Regressions in the systemd reconciler, each reached through a scripted
// systemctl on ALBEDO_SYSTEMCTL. The model in daemon_service_model_test.go
// finds these states among generated histories; these replay them.
package entrypoint

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/loginservice"
	"albedo/cli/internal/terminal"
)

// scriptedManager installs a systemctl that logs each call and answers
// show with the file named by the shown variable.
func scriptedManager(t *testing.T, script string) (home, log string) {
	t.Helper()
	root := t.TempDir()
	home = filepath.Join(root, "home")
	if err := os.MkdirAll(home, 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", root)
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(root, "config"))
	log = filepath.Join(root, "calls")
	manager := filepath.Join(root, "systemctl")
	body := "#!/bin/sh\nroot='" + root + "'\nshift\necho \"$1\" >> \"$root/calls\"\n" + script
	if err := os.WriteFile(manager, []byte(body), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ALBEDO_SYSTEMCTL", manager)
	return home, log
}

func mutations(t *testing.T, log string) []string {
	t.Helper()
	data, _ := os.ReadFile(log)
	var verbs []string
	for verb := range strings.FieldsSeq(string(data)) {
		if verb != "show" {
			verbs = append(verbs, verb)
		}
	}
	return verbs
}

func testConnector(home string) *connector {
	return &connector{options: localdaemon.LocalOptions{HomeDir: home}, term: &terminal.Service{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}}
}

// An uninstall that removed its file but failed to reload leaves the manager
// holding the old definition. Status then advised install or uninstall, and
// both refused the unit as unsupported, so only a manual daemon-reload could
// finish the removal.
func TestUninstallFinishesARemovalWhoseReloadFailed(t *testing.T) {
	home, log := scriptedManager(t, `case "$1" in show) cat "$root/show";; esac`+"\n")
	unit, err := loginservice.ForDaemon(home)
	if err != nil {
		t.Fatal(err)
	}
	show := "LoadState=loaded\nActiveState=inactive\nSubState=dead\nMainPID=0\nJob=\nInvocationID=\nFragmentPath=" + unit.Path() + "\nNeedDaemonReload=yes\nUnitFileState=disabled\n"
	if err = os.WriteFile(filepath.Join(filepath.Dir(log), "show"), []byte(show), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = testConnector(home).Uninstall(t.Context()); err != nil {
		t.Fatalf("the interrupted removal was not finished: %v", err)
	}
	if got := mutations(t, log); strings.Join(got, " ") != "daemon-reload" {
		t.Fatalf("finishing the removal asked the manager for %v, not one daemon-reload", got)
	}
}
