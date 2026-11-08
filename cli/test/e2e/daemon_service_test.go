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
	// A stale loaded definition can need reconciliation even without the reload flag.
	loadedFile := filepath.Join(home, "daemon-unit-loaded")
	loaded, readErr := os.ReadFile(loadedFile)
	if readErr != nil {
		t.Fatal(readErr)
	}
	if err := os.WriteFile(loadedFile, bytes.ReplaceAll(loaded, []byte(suite.cli), []byte("/old/bin/albedo")), 0600); err != nil {
		t.Fatal(err)
	}
	properties := filepath.Join(home, "daemon-properties.json")
	if err := os.WriteFile(properties, []byte(`{"NeedDaemonReload":"no"}`), 0600); err != nil {
		t.Fatal(err)
	}
	if status().Class != localdaemon.UnsafeService {
		t.Fatal("loaded drift was accepted")
	}
	must("daemon", "install")
	if status().Class != localdaemon.ManagedService || status().Pid != first.Pid {
		t.Fatal("install did not reconcile the loaded definition without a restart")
	}
	if err := os.Remove(properties); err != nil {
		t.Fatal(err)
	}
	must("daemon", "--stop", "--kernels")
	if stopped := status(); stopped.Class != localdaemon.ServiceIdle || stopped.Pid != 0 {
		t.Fatal("HTTP stop did not leave unit idle")
	}
	must("daemon", "install")
	if status().Class != localdaemon.ServiceIdle {
		t.Fatal("refresh started a stopped service")
	}
	// Connect must wait for a stop in progress, then start the idle service.
	if err := os.WriteFile(properties, []byte(`{"ActiveState":"deactivating"}`), 0600); err != nil {
		t.Fatal(err)
	}
	_ = os.Remove(filepath.Join(home, "show-count"))
	connected := make(chan error, 1)
	go func() {
		output, err := run("daemon")
		if err != nil {
			err = fmt.Errorf("connect during stop: %w: %s", err, output)
		}
		connected <- err
	}()
	deadline := time.Now().Add(10 * time.Second)
	for {
		data, _ := os.ReadFile(filepath.Join(home, "show-count"))
		count, _ := strconv.Atoi(string(data))
		if count >= 3 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("Connect did not observe the stopping service")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := os.Remove(properties); err != nil {
		t.Fatal(err)
	}
	if err := <-connected; err != nil {
		t.Fatal(err)
	}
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
	if err = os.Remove(home); err != nil {
		t.Fatal(err)
	}
	for _, verb := range []string{"install", "uninstall"} {
		if output, runErr := run("daemon", verb); runErr == nil {
			t.Fatalf("foreign symlink accepted: %s", output)
		}
	}
	if _, err = os.Stat(home); !os.IsNotExist(err) {
		t.Fatal("foreign refusal created daemon home")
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

// declaredDaemonFixture uses a real generated HM sample and a private symlink.
// Cleanup owns that exact stub registration; production uninstall must refuse it.
func declaredDaemonFixture(t *testing.T) (string, string, string, func(...string) (string, error)) {
	t.Helper()
	home, env, run := daemonServiceFixture(t)
	var config string
	for index, entry := range env {
		if strings.HasPrefix(entry, "HOME=") {
			env[index] = "HOME=" + filepath.Dir(home)
		}
		if value, ok := strings.CutPrefix(entry, "XDG_CONFIG_HOME="); ok {
			config = value
		}
	}
	path := filepath.Join(config, "systemd/user/albedo.service")
	if err := os.WriteFile(filepath.Join(home, "daemon-unit-name"), []byte("albedo.service"), 0600); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(t.TempDir(), "daemon.service")
	data, err := os.ReadFile(filepath.Join(suite.root, "cli/internal/loginservice/testdata/home-manager/daemon.service"))
	if err != nil {
		t.Fatal(err)
	}
	// The CLI is the fixture's actual bin/albedo; the renderer sample stays independent.
	quote := func(value string) string { return strings.NewReplacer(`\`, `\\`, `"`, `\"`, "%", "%%").Replace(value) }
	data = []byte(strings.NewReplacer("@HOME@", quote(home), "@EXECUTABLE@", quote(suite.cli), "@PATH@", quote(os.Getenv("PATH"))).Replace(string(data)))
	if err = os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(target, data, 0600); err != nil {
		t.Fatal(err)
	}
	if err = os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(home, "daemon-unit-loaded"), data, 0600); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		for _, name := range []string{"daemon-properties.json", "show-hook.json", "reset-failed-replace-link", "start-replace-link"} {
			_ = os.Remove(filepath.Join(home, name))
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if snapshot, readErr := readDaemonSnapshot(home); readErr == nil {
			connection, attachErr := daemon.Attach(ctx, snapshot, nil)
			if attachErr == nil {
				stopErr := daemon.StopDaemon(ctx, connection, true)
				connection.HTTPClient().CloseIdleConnections()
				if stopErr != nil {
					t.Errorf("declared cleanup shutdown: %v", stopErr)
				}
				if waitErr := daemon.WaitForExit(ctx, snapshot.Pid); waitErr != nil {
					t.Errorf("declared cleanup wait: %v", waitErr)
				}
			} else if !awaitExit(snapshot.Pid, time.Second) {
				t.Errorf("declared cleanup attach: %v", attachErr)
			}
		}
		// Exact private stub state, never a manager operation against a user service.
		for _, name := range []string{path, filepath.Join(home, "daemon-unit-loaded"), filepath.Join(home, "daemon-service-stub.json")} {
			_ = os.Remove(name)
		}
	})
	return home, path, target, run
}

func TestDaemonServiceDeclaredLifecycleAndReadOnlyRefusal(t *testing.T) {
	home, path, target, run := declaredDaemonFixture(t)
	must := func(args ...string) string {
		t.Helper()
		output, err := run(args...)
		if err != nil {
			t.Fatalf("%v: %v %s", args, err, output)
		}
		return output
	}
	must("daemon")
	var first localdaemon.ServiceStatus
	if err := json.Unmarshal([]byte(must("daemon", "status", "--json")), &first); err != nil {
		t.Fatal(err)
	}
	if first.Class != localdaemon.ManagedService || first.Pid == 0 || first.Pid != first.MainPID || !strings.Contains(first.Note, "externally managed") {
		t.Fatalf("declared identity: %+v", first)
	}
	// Two registrations are ambiguous even when they name the same home.
	digest := sha256.Sum256([]byte(home))
	legacyPath := filepath.Join(filepath.Dir(path), fmt.Sprintf("systems.albedo.daemon-%x.service", digest[:8]))
	declaration, conflictErr := os.ReadFile(target)
	if conflictErr != nil {
		t.Fatal(conflictErr)
	}
	if conflictErr = os.WriteFile(legacyPath, declaration, 0600); conflictErr != nil {
		t.Fatal(conflictErr)
	}
	t.Cleanup(func() { _ = os.Remove(legacyPath) })
	var conflict localdaemon.ServiceStatus
	if conflictErr = json.Unmarshal([]byte(must("daemon", "status", "--json")), &conflict); conflictErr != nil || conflict.Class != localdaemon.UnsafeService || !strings.Contains(conflict.Problem, "both") {
		t.Fatalf("competing registrations: %+v %v", conflict, conflictErr)
	}
	must("daemon") // Authenticated attachment remains available.
	if output, stopErr := run("daemon", "--stop", "--kernels"); stopErr == nil {
		t.Fatalf("conflicting registrations permitted shutdown: %s", output)
	}
	found, discoveryErr := localdaemon.Discover(t.Context(), home)
	if discoveryErr != nil || found.Kind != localdaemon.Running || found.Snapshot.Pid != first.Pid {
		t.Fatalf("refused shutdown changed the authenticated daemon: %+v %v", found, discoveryErr)
	}
	if conflictErr = os.Remove(legacyPath); conflictErr != nil {
		t.Fatal(conflictErr)
	}
	linkInfo, _ := os.Lstat(path)
	targetInfo, _ := os.Stat(target)
	before, _ := os.ReadFile(target)
	// Both commands must refuse before taking launcher.lock or talking to the manager,
	// including when the service is transitioning.
	for _, transition := range []bool{false, true} {
		if transition {
			if err := os.WriteFile(filepath.Join(home, "daemon-properties.json"), []byte(`{"ActiveState":"activating","Job":"1 job"}`), 0600); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.Remove(filepath.Join(home, "launcher.lock")); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(home, "service-stub.log"), nil, 0600); err != nil {
			t.Fatal(err)
		}
		for _, verb := range []string{"install", "uninstall"} {
			if output, err := run("daemon", verb); err == nil {
				t.Fatalf("%s accepted external ownership: %s", verb, output)
			}
		}
		if _, err := os.Stat(filepath.Join(home, "launcher.lock")); !os.IsNotExist(err) {
			t.Fatal("refusal created launcher lock")
		}
		log, _ := os.ReadFile(filepath.Join(home, "service-stub.log"))
		if len(log) != 0 {
			t.Fatalf("refusal contacted manager: %s", log)
		}
		afterLink, _ := os.Lstat(path)
		afterTarget, _ := os.Stat(target)
		after, _ := os.ReadFile(target)
		if !os.SameFile(linkInfo, afterLink) || !os.SameFile(targetInfo, afterTarget) || !bytes.Equal(before, after) {
			t.Fatal("refusal changed declaration")
		}
		// Recreate only fixture lock so each refusal iteration starts without it.
		if err := os.WriteFile(filepath.Join(home, "launcher.lock"), nil, 0600); err != nil {
			t.Fatal(err)
		}
	}
	_ = os.Remove(filepath.Join(home, "daemon-properties.json"))
	must("daemon", "--stop", "--kernels")
	must("daemon")
	var second localdaemon.ServiceStatus
	if err := json.Unmarshal([]byte(must("daemon", "status", "--json")), &second); err != nil || second.Class != localdaemon.ManagedService || second.Pid == first.Pid {
		t.Fatalf("declared restart: %+v %v", second, err)
	}
	must("daemon", "--stop", "--kernels")
	if unlinkErr := os.Remove(path); unlinkErr != nil {
		t.Fatal(unlinkErr)
	}
	t.Cleanup(func() {
		if _, readErr := os.Lstat(path); os.IsNotExist(readErr) {
			_ = os.Symlink(target, path)
		}
	})
	mutationsBefore := daemonServiceMutations(t, home)
	if output, startErr := run("daemon"); startErr == nil {
		t.Fatalf("loaded declaration without its file allowed direct launch: %s", output)
	}
	if !slices.Equal(mutationsBefore, daemonServiceMutations(t, home)) {
		t.Fatal("missing source refusal mutated the manager")
	}
	found, discoveryErr = localdaemon.Discover(t.Context(), home)
	if discoveryErr != nil || (found.Kind != localdaemon.Absent && found.Kind != localdaemon.Stale) {
		t.Fatalf("missing source refusal started a daemon: %+v %v", found, discoveryErr)
	}
	if linkErr := os.Symlink(target, path); linkErr != nil {
		t.Fatal(linkErr)
	}

}

func TestDaemonServiceDeclaredReplacementBoundaries(t *testing.T) {
	for boundary, refusal := range map[string]string{
		"failed manager reply":     "service declaration changed while checking daemon identity",
		"after reset":              "service declaration changed before start",
		"readiness":                "service declaration changed during startup",
		"transition manager reply": "service declaration changed while checking daemon identity",
	} {
		t.Run(boundary, func(t *testing.T) {
			home, path, target, run := declaredDaemonFixture(t)
			write := func(name, contents string) {
				t.Helper()
				if err := os.WriteFile(filepath.Join(home, name), []byte(contents), 0600); err != nil {
					t.Fatal(err)
				}
			}
			args := []string{"daemon"}
			switch boundary {
			case "failed manager reply":
				write("daemon-properties.json", `{"ActiveState":"failed"}`)
				// Replace an intermediate directory link with the same target and bytes.
				middle := filepath.Join(t.TempDir(), "middle")
				if err := os.Symlink(filepath.Dir(target), middle); err != nil {
					t.Fatal(err)
				}
				if err := os.Remove(path); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(filepath.Join(middle, filepath.Base(target)), path); err != nil {
					t.Fatal(err)
				}
				hook, _ := json.Marshal(map[string]any{"state": "failed", "replace_path": middle, "replace_link": filepath.Dir(target)})
				write("show-hook.json", string(hook))
			case "after reset":
				write("daemon-properties.json", `{"ActiveState":"failed"}`)
				write("reset-failed-replace-link", target)
			case "readiness":
				write("start-replace-link", target)
			case "transition manager reply":
				write("daemon-properties.json", `{"ActiveState":"activating","Job":"1 job"}`)
				hook, _ := json.Marshal(map[string]any{"state": "activating", "replace_link": target})
				write("show-hook.json", string(hook))
				args = []string{"daemon", "--stop"}
			}
			output, err := run(args...)
			if err == nil || !strings.Contains(output, refusal) {
				t.Fatalf("replacement at %s accepted: %v %s", boundary, err, output)
			}
			log, err := os.ReadFile(filepath.Join(home, "service-stub.log"))
			if err != nil {
				t.Fatal(err)
			}
			if boundary != "readiness" && strings.Contains(string(log), `["start",`) {
				t.Fatalf("replacement permitted start: %s", log)
			}
			if boundary == "failed manager reply" && strings.Contains(string(log), `["reset-failed",`) {
				t.Fatalf("replacement permitted reset: %s", log)
			}
			if boundary == "after reset" && strings.Count(string(log), `["reset-failed",`) != 1 {
				t.Fatalf("replacement did not follow exactly one reset: %s", log)
			}
		})
	}
}

func TestDaemonServiceDeclaredLoadedDriftCannotStart(t *testing.T) {
	home, _, target, run := declaredDaemonFixture(t)
	original, err := os.ReadFile(target)
	if err != nil {
		t.Fatal(err)
	}
	changed := bytes.Replace(original, []byte("[Service]"), []byte("[Service]\nEnvironment=\"ALBEDO_ROOT=/another/root\""), 1)
	if err = os.WriteFile(target, changed, 0600); err != nil {
		t.Fatal(err)
	}
	// Even an apparently fresh manager cannot authorize a different source contract.
	if err = os.WriteFile(filepath.Join(home, "daemon-properties.json"), []byte(`{"NeedDaemonReload":"no"}`), 0600); err != nil {
		t.Fatal(err)
	}
	output, err := run("daemon", "status", "--json")
	if err != nil {
		t.Fatalf("status: %v %s", err, output)
	}
	var status localdaemon.ServiceStatus
	if err = json.Unmarshal([]byte(output), &status); err != nil || status.Class != localdaemon.UnsafeService {
		t.Fatalf("drift classification: %+v %v", status, err)
	}
	if output, err = run("daemon"); err == nil {
		t.Fatalf("drift allowed start: %s", output)
	}
	log, err := os.ReadFile(filepath.Join(home, "service-stub.log"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(log), `["start",`) || strings.Contains(string(log), `["daemon-reload"`) {
		t.Fatal("drift triggered service mutation")
	}
	if _, err = os.Stat(filepath.Join(home, "daemon.json")); !os.IsNotExist(err) {
		t.Fatal("drift fell through to direct launch")
	}
}
