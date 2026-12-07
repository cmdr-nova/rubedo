package cli

import (
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// A web registration another tool declared (home-manager, nix-darwin) belongs
// to that tool: install, uninstall and --save refuse it without rewriting the
// definition or asking the service manager to change anything.
func TestDeclaredWebRegistrationCannotBeReplacedByCLI(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("the systemctl stub stands in for systemd")
	}
	upgradeHome(t)
	userHome := t.TempDir()
	t.Setenv("HOME", userHome)
	t.Setenv("ALBEDO_HOME", filepath.Join(userHome, ".albedo"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(userHome, ".config"))
	calls, _ := serviceStub(t)
	declared := filepath.Join(userHome, ".config", "systemd", "user", "albedo-web.service")
	if err := os.MkdirAll(filepath.Dir(declared), 0o700); err != nil {
		t.Fatal(err)
	}
	const original = "externally declared"
	if err := os.WriteFile(declared, []byte(original), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{{"install"}, {"uninstall"}, {"--save"}} {
		streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
		if err := ExecuteComponent(t.Context(), WebRoot, args, Dependencies{}, streams); err == nil {
			t.Fatalf("%v replaced the declared registration", args)
		}
	}
	if data, err := os.ReadFile(declared); err != nil || string(data) != original { //nolint:gosec // G304: test temp dir path
		t.Fatalf("declared registration changed: %q (%v)", data, err)
	}
	for _, call := range serviceCalls(t, calls) {
		if fields := strings.Fields(call); len(fields) > 1 && fields[1] != "show" {
			t.Fatalf("asked the manager to %q", call)
		}
	}
	if entries, err := os.ReadDir(filepath.Dir(declared)); err != nil || len(entries) != 1 {
		t.Fatalf("a CLI registration appeared beside the declared one: %v %v", entries, err)
	}
}
