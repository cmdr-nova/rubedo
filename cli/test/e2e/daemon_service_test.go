//go:build linux

package e2e

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/loginservice"
)

func daemonServiceFixture(t *testing.T) (string, []string, func(...string) (string, error)) {
	t.Helper()
	home := filepath.Join(t.TempDir(), "home with % and $", ".albedo")
	if err := os.MkdirAll(home, 0700); err != nil {
		t.Fatal(err)
	}
	config := t.TempDir()
	env := append(slices.Clone(suite.env), "ALBEDO_HOME="+home, "XDG_CONFIG_HOME="+config, "ALBEDO_SYSTEMCTL="+filepath.Join(suite.root, "cli/test/e2e/login_service_stub.py"))
	runContext := func(ctx context.Context, args ...string) (string, error) {
		cmd := exec.CommandContext(ctx, suite.cli, args...)
		cmd.Env = env
		output, err := cmd.CombinedOutput()
		return string(output), err
	}
	run := func(args ...string) (string, error) { return runContext(t.Context(), args...) }
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
		defer cancel()
		for _, name := range []string{"daemon-properties.json", "service-stub-fail", "fail-after-start", "fail-after-enable", "reload-fault.json", "replacement-on-exit", "start-reply-gate", "fail-after-disable"} {
			_ = os.Remove(filepath.Join(home, name))
		}
		snapshot, _ := readDaemonSnapshot(home)
		if _, err := os.Stat(filepath.Join(home, "daemon-service-stub.json")); err == nil {
			if output, stopErr := runContext(ctx, "daemon", "--stop", "--kernels"); stopErr != nil {
				t.Errorf("service cleanup stop: %v %s", stopErr, output)
			}
			if output, uninstallErr := runContext(ctx, "daemon", "uninstall"); uninstallErr != nil {
				t.Errorf("service cleanup uninstall: %v %s", uninstallErr, output)
			}
		}
		if snapshot.Pid > 0 && !awaitExit(snapshot.Pid, 5*time.Second) {
			t.Errorf("fixture daemon %d survived cleanup", snapshot.Pid)
		}
	})
	return home, env, run
}

func daemonServiceMutations(t *testing.T, home string) []string {
	t.Helper()
	log, err := os.ReadFile(filepath.Join(home, "service-stub.log"))
	if err != nil {
		t.Fatal(err)
	}
	var mutations []string
	for line := range strings.SplitSeq(strings.TrimSpace(string(log)), "\n") {
		if line == "" {
			continue
		}
		var arguments []string
		if err = json.Unmarshal([]byte(line), &arguments); err != nil || len(arguments) == 0 {
			t.Fatalf("invalid manager call: %s", line)
		}
		if arguments[0] != "show" {
			mutations = append(mutations, line)
		}
	}
	return mutations
}

func TestDaemonServiceLifecycle(t *testing.T) {
	home, _, run := daemonServiceFixture(t)
	must := func(args ...string) string {
		t.Helper()
		output, err := run(args...)
		if err != nil {
			t.Fatalf("%v: %v: %s", args, err, output)
		}
		return output
	}
	status := func() localdaemon.ServiceStatus {
		t.Helper()
		var value localdaemon.ServiceStatus
		if err := json.Unmarshal([]byte(must("daemon", "status", "--json")), &value); err != nil {
			t.Fatal(err)
		}
		return value
	}
	if output := must("daemon", "status"); !strings.Contains(output, "daemon: not running") || !strings.Contains(output, "service: not installed") {
		t.Fatalf("empty home status: %s", output)
	}
	must("daemon", "install")
	first := status()
	if first.Class != localdaemon.ManagedService || first.Pid != first.MainPID || first.Pid == 0 {
		t.Fatalf("service did not own daemon: %+v", first)
	}
	must("daemon")
	must("daemon", "install")
	if status().Pid != first.Pid {
		t.Fatal("attach/refresh replaced managed daemon")
	}
	must("daemon", "--stop", "--kernels")
	if stopped := status(); stopped.Class != localdaemon.ServiceIdle || stopped.Pid != 0 {
		t.Fatal("HTTP stop did not leave unit idle")
	}
	must("daemon", "install")
	if status().Class != localdaemon.ServiceIdle {
		t.Fatal("refresh started a stopped service")
	}
	must("daemon")
	if status().Pid == first.Pid {
		t.Fatal("service did not start again")
	}
	must("daemon", "uninstall")
	must("daemon")
	if status().Class != localdaemon.NoService {
		t.Fatal("uninstall did not restore standalone launch")
	}
	must("daemon", "--stop")
	data, err := os.ReadFile(filepath.Join(home, "service-stub.log"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), `["stop",`) {
		t.Fatal("lifecycle used a name-addressed stop instead of instance-bound HTTP shutdown")
	}
}

func TestDaemonServiceFailedStartLeavesRegistration(t *testing.T) {
	home, _, run := daemonServiceFixture(t)
	if err := os.WriteFile(filepath.Join(home, "fail-after-start"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	output, err := run("daemon", "install")
	if err == nil || !strings.Contains(output, "configuration left in place") {
		t.Fatalf("ambiguous start was not reported: %v %s", err, output)
	}
	if _, err = os.Stat(filepath.Join(home, "daemon-unit-loaded")); err != nil {
		t.Fatal("ambiguous start deleted registration")
	}
	data, err := os.ReadFile(filepath.Join(home, "service-stub.log"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), `["disable",`) || strings.Contains(string(data), `["stop",`) {
		t.Fatal("ambiguous start triggered destructive rollback")
	}
	_ = os.Remove(filepath.Join(home, "fail-after-start"))
}

func TestDaemonServiceRegisteredElsewhereBlocksDirectLaunch(t *testing.T) {
	home, _, run := daemonServiceFixture(t)
	if err := os.WriteFile(filepath.Join(home, "daemon-properties.json"), []byte(`{"LoadState":"loaded","FragmentPath":"/etc/systemd/user/foreign.service"}`), 0600); err != nil {
		t.Fatal(err)
	}
	output, err := run("daemon")
	if err == nil || !strings.Contains(output, "inspect with albedo daemon status") {
		t.Fatalf("foreign registration permitted launch: %v %s", err, output)
	}
	if _, err = os.Stat(filepath.Join(home, "daemon.json")); !os.IsNotExist(err) {
		t.Fatal("a standalone daemon was spawned")
	}
}

func TestDaemonServiceForeignSymlinkIsNeverReplaced(t *testing.T) {
	_, env, run := daemonServiceFixture(t)
	var home, config string
	for _, entry := range env {
		if value, ok := strings.CutPrefix(entry, "ALBEDO_HOME="); ok {
			home = value
		}
		if value, ok := strings.CutPrefix(entry, "XDG_CONFIG_HOME="); ok {
			config = value
		}
	}
	original := os.Getenv("XDG_CONFIG_HOME")
	t.Setenv("XDG_CONFIG_HOME", config)
	unit, err := loginservice.ForDaemon(home)
	t.Setenv("XDG_CONFIG_HOME", original)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.MkdirAll(filepath.Dir(unit.Path()), 0700); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(t.TempDir(), "missing-target")
	if err = os.Symlink(target, unit.Path()); err != nil {
		t.Fatal(err)
	}
	if output, err := run("daemon", "install"); err == nil {
		t.Fatalf("foreign symlink accepted: %s", output)
	}
	if value, err := os.Readlink(unit.Path()); err != nil || value != target {
		t.Fatalf("foreign symlink changed: %q %v", value, err)
	}
}

func TestDaemonServiceFailedEnableKeepsEnabledRegistration(t *testing.T) {
	home, _, run := daemonServiceFixture(t)
	if err := os.WriteFile(filepath.Join(home, "fail-after-enable"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	output, err := run("daemon", "install")
	if err == nil || !strings.Contains(output, "configuration left in place") {
		t.Fatalf("partial enable was not reported: %v %s", err, output)
	}
	if _, err = os.Stat(filepath.Join(home, "daemon-unit-enabled")); err != nil {
		t.Fatal("partial enable was destructively undone")
	}
	_ = os.Remove(filepath.Join(home, "fail-after-enable"))
}

func TestDaemonServiceOverrideRefusesShutdown(t *testing.T) {
	home, _, run := daemonServiceFixture(t)
	if output, err := run("daemon", "install"); err != nil {
		t.Fatalf("install: %v %s", err, output)
	}
	if err := os.WriteFile(filepath.Join(home, "daemon-properties.json"), []byte(`{"KillMode":"control-group"}`), 0600); err != nil {
		t.Fatal(err)
	}
	if output, err := run("daemon", "--stop", "--kernels"); err == nil || !strings.Contains(output, "KillMode") {
		t.Fatalf("unsafe contract permitted shutdown: %v %s", err, output)
	}
	if output, err := run("daemon"); err != nil {
		t.Fatalf("read-only attachment refused: %v %s", err, output)
	}
}

func TestDaemonServiceExecSanitizesInheritedControls(t *testing.T) {
	home, env, _ := daemonServiceFixture(t)
	env = append(env, "ALBEDO_PARENT_PID=99999999", "ALBEDO_STANDBY_SERVE=/not/a/standby", "ALBEDO_STANDBY_ENV=poison", "ALBEDO_STANDBY_DIR=/not/a/standby", "ALBEDO_MODEL=poison", "ALBEDO_API_KEY=poison")
	cmd := exec.CommandContext(t.Context(), suite.cli, "daemon", "install")
	cmd.Env = env
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("install with inherited controls: %v %s", err, output)
	}
	snapshot, err := readDaemonSnapshot(home)
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join("/proc", strconv.Itoa(snapshot.Pid), "environ"))
	if err != nil {
		t.Fatal(err)
	}
	for entry := range strings.SplitSeq(string(data), "\x00") {
		key, _, _ := strings.Cut(entry, "=")
		if key == "ALBEDO_PARENT_PID" || strings.HasPrefix(key, "ALBEDO_STANDBY") || key == "ALBEDO_MODEL" || key == "ALBEDO_API_KEY" {
			t.Fatalf("service inherited forbidden control %s", key)
		}
	}
}

func TestDaemonServiceCancelledSubmittedStartIsNotUndone(t *testing.T) {
	home, env, _ := daemonServiceFixture(t)
	if err := syscall.Mkfifo(filepath.Join(home, "start-reply-gate"), 0600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.CommandContext(t.Context(), suite.cli, "daemon", "install")
	cmd.Env = env
	var output bytes.Buffer
	cmd.Stdout = &output
	cmd.Stderr = &output
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}
	})
	deadline := time.NewTimer(10 * time.Second)
	defer deadline.Stop()
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	for {
		if _, err := os.Stat(filepath.Join(home, "start-submitted")); err == nil {
			break
		}
		select {
		case <-deadline.C:
			t.Fatal("start was not submitted")
		case <-ticker.C:
		}
	}
	if err := cmd.Process.Signal(os.Interrupt); err != nil {
		t.Fatal(err)
	}
	if err := cmd.Wait(); err == nil || !strings.Contains(output.String(), "configuration left in place") {
		t.Fatalf("cancelled install: %v %s", err, output.String())
	}
	_ = os.Remove(filepath.Join(home, "start-reply-gate"))
	data, err := os.ReadFile(filepath.Join(home, "service-stub.log"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), `["stop",`) || strings.Contains(string(data), `["disable",`) {
		t.Fatal("cancelled start was destructively undone")
	}
}

func TestDaemonServiceManagerFailureAllowsOnlyAttachment(t *testing.T) {
	home, _, run := daemonServiceFixture(t)
	if output, err := run("daemon"); err != nil {
		t.Fatalf("standalone launch: %v %s", err, output)
	}
	if err := os.WriteFile(filepath.Join(home, "service-stub-fail"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	if output, err := run("daemon"); err != nil {
		t.Fatalf("attachment during manager failure: %v %s", err, output)
	}
	if output, err := run("daemon", "--stop"); err == nil {
		t.Fatalf("shutdown during manager failure: %s", output)
	}
	_ = os.Remove(filepath.Join(home, "service-stub-fail"))
	if output, err := run("daemon", "--stop", "--kernels"); err != nil {
		t.Fatalf("stop: %v %s", err, output)
	}
	if err := os.WriteFile(filepath.Join(home, "service-stub-fail"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	if output, err := run("daemon"); err == nil {
		t.Fatalf("launch during manager failure: %s", output)
	}
}

func TestDaemonServicePreStartCleanupPreservesOtherChanges(t *testing.T) {
	for _, test := range []struct {
		name, fault string
		preserve    bool
	}{
		{"reload failure", `{}`, false},
		{"external edit", `{"external_edit":true}`, true},
		{"failed observation", `{"manager_unavailable":true}`, true},
		{"companion registration", `{"companion":true}`, true},
	} {
		t.Run(test.name, func(t *testing.T) {
			home, env, run := daemonServiceFixture(t)
			var companionPath, publishedPath string
			if test.name == "companion registration" {
				for index, entry := range env {
					if strings.HasPrefix(entry, "HOME=") {
						env[index] = "HOME=" + filepath.Dir(home)
					}
					if config, ok := strings.CutPrefix(entry, "XDG_CONFIG_HOME="); ok {
						companionPath = filepath.Join(config, "systemd/user/albedo.service")
						digest := sha256.Sum256([]byte(home))
						publishedPath = filepath.Join(config, "systemd/user", fmt.Sprintf("systems.albedo.daemon-%x.service", digest[:8]))
					}
				}
				t.Cleanup(func() { _ = os.Remove(companionPath) })
			}
			if err := os.WriteFile(filepath.Join(home, "reload-fault.json"), []byte(test.fault), 0600); err != nil {
				t.Fatal(err)
			}
			installOutput, installErr := run("daemon", "install")
			if installErr == nil {
				t.Fatalf("faulted install succeeded: %s", installOutput)
			}
			data, err := os.ReadFile(filepath.Join(home, "daemon-unit-loaded"))
			if test.preserve {
				if err != nil || len(data) == 0 {
					t.Fatalf("uncertain registration was removed: %v", err)
				}
			} else if !os.IsNotExist(err) {
				t.Fatalf("new file was not removed before cleanup reload: %v", err)
			}
			if test.name == "companion registration" {
				published, readErr := os.ReadFile(publishedPath)
				if readErr != nil || !bytes.Equal(published, data) {
					t.Fatal("cleanup changed the published unit after observing a companion")
				}
				if _, statErr := os.Stat(companionPath); statErr != nil {
					t.Fatal("cleanup removed the companion")
				}
				if calls := daemonServiceMutations(t, home); !slices.Equal(calls, []string{`["daemon-reload"]`}) {
					t.Fatalf("cleanup submitted mutations after observing a conflict: %v", calls)
				}
				if !strings.Contains(installOutput, "competing daemon registration") {
					t.Fatalf("observed conflict was not reported: %s", installOutput)
				}
			}
			if test.name == "external edit" {
				output, statusErr := run("daemon", "status", "--json")
				if statusErr != nil || !strings.Contains(output, "edits outside") {
					t.Fatalf("external file edit was overwritten: %v %s", statusErr, output)
				}
				output, retryErr := run("daemon", "install")
				if retryErr == nil || !strings.Contains(output, "edits outside") || strings.Contains(output, "Home Manager") {
					t.Fatalf("edited CLI file lost its diagnostic: %v %s", retryErr, output)
				}
			}
			log, err := os.ReadFile(filepath.Join(home, "service-stub.log"))
			if err != nil {
				t.Fatal(err)
			}
			if strings.Contains(string(log), `["start",`) || strings.Contains(string(log), `["enable",`) {
				t.Fatal("failed preflight submitted a service job")
			}
		})
	}
}

func TestDaemonServiceFailedRefreshRestoresPreviousFileBeforeReload(t *testing.T) {
	home, env, run := daemonServiceFixture(t)
	if output, err := run("daemon", "install"); err != nil {
		t.Fatalf("install: %v %s", err, output)
	}
	if output, err := run("daemon", "--stop", "--kernels"); err != nil {
		t.Fatalf("stop: %v %s", err, output)
	}
	previous, err := os.ReadFile(filepath.Join(home, "daemon-unit-loaded"))
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(home, "reload-fault.json"), []byte(`{}`), 0600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.CommandContext(t.Context(), suite.cli, "daemon", "install")
	cmd.Env = append(env, "ALBEDO_ROOT="+t.TempDir())
	if output, refreshErr := cmd.CombinedOutput(); refreshErr == nil || !strings.Contains(string(output), "previous configuration restored") {
		t.Fatalf("failed refresh: %v %s", refreshErr, output)
	}
	loaded, err := os.ReadFile(filepath.Join(home, "daemon-unit-loaded"))
	if err != nil || !bytes.Equal(previous, loaded) {
		t.Fatalf("previous definition was not restored before reload: %v", err)
	}
}

func TestDaemonServiceShutdownDoesNotChaseChangedInvocation(t *testing.T) {
	home, _, run := daemonServiceFixture(t)
	if output, err := run("daemon", "install"); err != nil {
		t.Fatalf("install: %v %s", err, output)
	}
	if err := os.WriteFile(filepath.Join(home, "replacement-on-exit"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	if output, err := run("daemon", "--stop"); err == nil || !strings.Contains(output, "invocation changed") {
		t.Fatalf("changed invocation was not reported: %v %s", err, output)
	}
	log, err := os.ReadFile(filepath.Join(home, "service-stub.log"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(log), `["stop",`) {
		t.Fatal("shutdown chased a replacement with a name-addressed stop")
	}
}

func TestDaemonServiceNonExecWrapperIsNotClaimed(t *testing.T) {
	home, env, _ := daemonServiceFixture(t)
	var selected string
	for _, entry := range env {
		if value, ok := strings.CutPrefix(entry, "ALBEDO_DAEMON="); ok {
			selected = value
		}
	}
	wrapper := filepath.Join(t.TempDir(), "non-exec-launcher")
	command := "#!/bin/sh\n'" + strings.ReplaceAll(selected, "'", "'\\''") + "' &\nwait\n"
	if err := os.WriteFile(wrapper, []byte(command), 0700); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		snapshot, err := readDaemonSnapshot(home)
		if err != nil {
			return
		}
		connection, err := daemon.Attach(ctx, snapshot, nil)
		if err == nil {
			_ = daemon.StopDaemon(ctx, connection, true)
			_ = daemon.WaitForExit(ctx, snapshot.Pid)
			connection.HTTPClient().CloseIdleConnections()
		}
	})
	cmd := exec.CommandContext(t.Context(), suite.cli, "daemon", "install")
	cmd.Env = append(env, "ALBEDO_DAEMON="+wrapper)
	if output, err := cmd.CombinedOutput(); err == nil || !strings.Contains(string(output), "configuration left in place") {
		t.Fatalf("non-exec launcher was claimed or undone: %v %s", err, output)
	}
	if _, err := os.Stat(filepath.Join(home, "daemon-unit-loaded")); err != nil {
		t.Fatal("unsupported launcher caused registration to be removed")
	}
}

func TestDaemonServiceReconcilesInterruptedRefreshWithoutChangingLifecycle(t *testing.T) {
	for _, state := range []string{"idle", "managed", "transitioning"} {
		t.Run(state, func(t *testing.T) {
			home, _, run := daemonServiceFixture(t)
			if output, err := run("daemon", "install"); err != nil {
				t.Fatalf("install: %v %s", err, output)
			}
			switch state {
			case "idle":
				if output, err := run("daemon", "--stop", "--kernels"); err != nil {
					t.Fatalf("stop: %v %s", err, output)
				}
			case "managed":
				if err := os.Remove(filepath.Join(home, "daemon-unit-enabled")); err != nil {
					t.Fatal(err)
				}
			}
			data, err := os.ReadFile(filepath.Join(home, "daemon-service-stub.json"))
			if err != nil {
				t.Fatal(err)
			}
			var record struct{ Path string }
			if err = json.Unmarshal(data, &record); err != nil {
				t.Fatal(err)
			}
			data, err = os.ReadFile(record.Path)
			if err != nil {
				t.Fatal(err)
			}
			lines := strings.Split(string(data), "\n")
			for index, line := range lines {
				if strings.HasPrefix(line, `Environment="ALBEDO_ROOT=`) {
					lines[index] = `Environment="ALBEDO_ROOT=/interrupted/root"`
				}
			}
			pending := []byte(strings.Join(lines, "\n"))
			if bytes.Equal(pending, data) {
				t.Fatal("fixture did not change the unit")
			}
			if err = os.WriteFile(record.Path, pending, 0600); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() {
				if restoreErr := os.WriteFile(record.Path, data, 0600); restoreErr != nil {
					t.Errorf("restore fixture definition: %v", restoreErr)
				}
			})
			if state == "transitioning" {
				if err = os.WriteFile(filepath.Join(home, "daemon-properties.json"), []byte(`{"ActiveState":"activating","Job":"1 job"}`), 0600); err != nil {
					t.Fatal(err)
				}
			}
			if err = os.WriteFile(filepath.Join(home, "service-stub.log"), nil, 0600); err != nil {
				t.Fatal(err)
			}
			output, installErr := run("daemon", "install")
			if (installErr != nil) != (state == "transitioning") {
				t.Fatalf("reconcile %s: %v %s", state, installErr, output)
			}
			log, err := os.ReadFile(filepath.Join(home, "service-stub.log"))
			if err != nil {
				t.Fatal(err)
			}
			if strings.Contains(string(log), `["start",`) || strings.Contains(string(log), `["enable",`) {
				t.Fatal("reconciliation changed lifecycle or enablement")
			}
			if state == "transitioning" {
				current, readErr := os.ReadFile(record.Path)
				if readErr != nil || !bytes.Equal(current, pending) {
					t.Fatal("transitional unit was rewritten")
				}
			}
		})
	}
}

func TestDaemonServiceFailedRunningRefreshRestoresItsDefinition(t *testing.T) {
	home, env, run := daemonServiceFixture(t)
	if output, err := run("daemon", "install"); err != nil {
		t.Fatalf("install: %v %s", err, output)
	}
	previous, err := os.ReadFile(filepath.Join(home, "daemon-unit-loaded"))
	if err != nil {
		t.Fatal(err)
	}
	before, err := readDaemonSnapshot(home)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(home, "reload-fault.json"), []byte(`{}`), 0600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.CommandContext(t.Context(), suite.cli, "daemon", "install")
	cmd.Env = append(env, "ALBEDO_ROOT="+t.TempDir())
	if output, refreshErr := cmd.CombinedOutput(); refreshErr == nil || !strings.Contains(string(output), "previous configuration restored") {
		t.Fatalf("running refresh: %v %s", refreshErr, output)
	}
	loaded, err := os.ReadFile(filepath.Join(home, "daemon-unit-loaded"))
	if err != nil || !bytes.Equal(loaded, previous) {
		t.Fatal("running service definition was not restored")
	}
	after, err := readDaemonSnapshot(home)
	if err != nil || after.Pid != before.Pid {
		t.Fatal("running refresh replaced the daemon")
	}
}
