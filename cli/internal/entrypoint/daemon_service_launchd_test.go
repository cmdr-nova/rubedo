//go:build linux

// Regressions in the launchd reconciler, replayed on Linux against the fake
// launchd. The model in daemon_service_launchd_model_test.go finds these
// states among generated histories.
package entrypoint

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"testing"

	"albedo/cli/internal/loginservice"
	"albedo/cli/internal/testwire"
)

// fakeLaunchdHome installs a fake launchd for a fresh default home.
func fakeLaunchdHome(t *testing.T) (*fakeLaunchd, loginservice.DaemonUnit, string) {
	t.Helper()
	checker, err := testwire.NewChecker()
	if err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	home := filepath.Join(root, ".albedo")
	launcher := filepath.Join(root, "albedo-daemon")
	if err = os.MkdirAll(home, 0700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(launcher, []byte("#!/bin/sh\nexit 1\n"), 0700); err != nil {
		t.Fatal(err)
	}
	for key, value := range map[string]string{"HOME": root, "ALBEDO_DAEMON": launcher, "ALBEDO_ROOT": "/opt/albedo", "ALBEDO_BUILD": "fake-build", "ALBEDO_STANDBY": "0", "ALBEDO_LAUNCHCTL": "", "ALBEDO_APPIMAGE_DAEMON": "", "APPIMAGE": ""} {
		t.Setenv(key, value)
	}
	var manager *fakeLaunchd
	t.Cleanup(loginservice.UseLaunchctl(func(ctx context.Context, args ...string) (string, string, error) {
		return manager.run(ctx, args...)
	}))
	unit, err := loginservice.ForDaemon(home)
	if err != nil {
		t.Fatal(err)
	}
	manager = newFakeLaunchd(checker, home, map[string]string{unit.Name(): unit.Path()})
	t.Cleanup(manager.close)
	return manager, unit, home
}

// When one launchctl print failed between uninstall's first observation and
// its classification, uninstall saw an unknown service, skipped the HTTP
// shutdown, and then booted the agent out, ending its ready daemon and the
// work it was draining.
func TestLaunchdUninstallKeepsADaemonItCouldNotClassify(t *testing.T) {
	manager, unit, home := fakeLaunchdHome(t)
	if _, err := testConnector(home).Install(context.Background()); err != nil {
		t.Fatal(err)
	}
	plist, _ := os.ReadFile(unit.Path())
	daemon := manager.job(unit.Name()).main
	// The third print is the one that classifies the service.
	manager.fault, manager.counts = &launchdFault{verb: "print", nth: 3, mode: launchdFaultBefore}, map[string]int{}
	if _, err := testConnector(home).Uninstall(context.Background()); err == nil {
		t.Fatal("uninstall succeeded without classifying the service")
	}
	if !manager.fired {
		t.Fatal("the fault never fired")
	}
	if !daemon.isAlive() || manager.job(unit.Name()).loaded == nil {
		t.Fatal("uninstall booted out the agent and its ready daemon")
	}
	if current, _ := os.ReadFile(unit.Path()); !bytes.Equal(current, plist) {
		t.Fatal("uninstall removed the plist")
	}
}
