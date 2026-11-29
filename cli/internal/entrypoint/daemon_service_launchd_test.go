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

// An agent whose plist was removed while launchd still held it was
// unsupported: status advised install or uninstall, and both refused it, so
// only a manual launchctl bootout could remove it. uninstall now finishes the
// removal, stopping the agent's daemon over HTTP first, and still forces
// nothing down when that shutdown fails.
func TestLaunchdUninstallFinishesAnAgentWhosePlistIsGone(t *testing.T) {
	for _, dies := range []bool{false, true} {
		t.Run(map[bool]string{false: "stopped", true: "shutdown fails"}[dies], func(t *testing.T) {
			manager, unit, home := fakeLaunchdHome(t)
			if _, err := testConnector(home).Install(context.Background()); err != nil {
				t.Fatal(err)
			}
			if err := os.Remove(unit.Path()); err != nil {
				t.Fatal(err)
			}
			daemon := manager.job(unit.Name()).main
			if dies {
				daemon.dieAtShutdown = func() {
					manager.mu.Lock()
					defer manager.mu.Unlock()
					manager.crash(unit.Name(), 3, false)
				}
			}
			_, err := testConnector(home).Uninstall(context.Background())
			loaded := manager.job(unit.Name()).loaded != nil
			if dies {
				if err == nil || !loaded {
					t.Fatalf("uninstall forced the agent down after its shutdown failed: %v", err)
				}
				return
			}
			if err != nil {
				t.Fatalf("uninstall refused an agent whose plist is gone: %v", err)
			}
			if loaded || daemon.isAlive() || daemon.shutdowns != 1 {
				t.Fatalf("uninstall left loaded=%v alive=%v after %d HTTP shutdowns", loaded, daemon.isAlive(), daemon.shutdowns)
			}
		})
	}
}

// When discovery failed against the daemon a loaded agent ran, as when its
// probe timed out, uninstall took the failure as nothing to stop and booted
// the agent out, ending its ready daemon without the HTTP shutdown that keeps
// kernels. It now keeps the agent, with or without its plist.
func TestLaunchdUninstallKeepsADaemonItCouldNotReach(t *testing.T) {
	for _, plistGone := range []bool{false, true} {
		t.Run(map[bool]string{false: "plist kept", true: "plist gone"}[plistGone], func(t *testing.T) {
			manager, unit, home := fakeLaunchdHome(t)
			if _, err := testConnector(home).Install(context.Background()); err != nil {
				t.Fatal(err)
			}
			if plistGone {
				if err := os.Remove(unit.Path()); err != nil {
					t.Fatal(err)
				}
			}
			plist, _ := os.ReadFile(unit.Path())
			daemon := manager.job(unit.Name()).main
			// The daemon refuses a token that is not its own, so discovery
			// fails while the daemon stays ready.
			record := filepath.Join(home, "daemon.json")
			data, err := os.ReadFile(record)
			if err != nil {
				t.Fatal(err)
			}
			if err = os.WriteFile(record, bytes.Replace(data, []byte(daemon.token), []byte("other-token"), 1), 0600); err != nil {
				t.Fatal(err)
			}
			if _, err = testConnector(home).Uninstall(context.Background()); err == nil {
				t.Fatal("uninstall succeeded without reaching the agent's daemon")
			}
			if !daemon.isAlive() || manager.job(unit.Name()).loaded == nil {
				t.Fatal("uninstall booted out the agent and its ready daemon")
			}
			if current, _ := os.ReadFile(unit.Path()); !bytes.Equal(current, plist) {
				t.Fatal("uninstall changed the plist")
			}
		})
	}
}
