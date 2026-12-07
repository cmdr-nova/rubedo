//go:build unix

package e2e

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/webui"
)

func loginManager(t *testing.T) {
	t.Helper()
	stub := filepath.Join(suite.root, "cli", "test", "e2e", "login_service_stub.py")
	original := suite.env
	suite.env = append(slices.Clone(suite.env), "ALBEDO_LAUNCHCTL="+stub, "ALBEDO_SYSTEMCTL="+stub)
	t.Cleanup(func() { suite.env = original })
}

func checkWebAPI(t *testing.T, url string, want int) {
	t.Helper()
	client := &http.Client{Transport: &http.Transport{}, Timeout: 10 * time.Second}
	defer client.CloseIdleConnections()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, url+"/api/sessions", nil)
	if err != nil {
		t.Fatal(err)
	}
	response, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_ = response.Body.Close()
	if response.StatusCode != want {
		t.Fatalf("GET %s/api/sessions: got %d, want %d", url, response.StatusCode, want)
	}
}

func TestWebLoginServiceStartsStopsAndForgets(t *testing.T) {
	loginManager(t)
	dist := t.TempDir()
	if err := os.WriteFile(filepath.Join(dist, "index.html"), []byte("web login service fixture"), 0o600); err != nil {
		t.Fatal(err)
	}
	suite.env = append(suite.env, "ALBEDO_WEB_DIST="+dist, "ALBEDO_DAEMON=/nix/store/stale-default/bin/albedo-daemon")
	t.Cleanup(func() { cli(t, "web", "--save") })
	addresses, addressErr := webui.NetworkAddresses()
	if addressErr != nil {
		t.Fatal(addressErr)
	}
	if len(addresses) == 0 {
		t.Skip("no non-loopback IPv4 address")
	}
	network := addresses[0] + "/32"
	actualCLI := suite.cli
	wrapper := func(target string) string {
		t.Helper()
		root := t.TempDir()
		source := filepath.Join(root, "wrapper.go")
		code := "package main\nimport (\"os\"; \"syscall\")\nfunc main() { panic(syscall.Exec(" + strconv.Quote(target) + ", os.Args, os.Environ())) }\n"
		if err := os.WriteFile(source, []byte(code), 0o600); err != nil {
			t.Fatal(err)
		}
		binary := filepath.Join(root, "wrapped-albedo")
		build := exec.CommandContext(t.Context(), "go", "build", "-o", binary, source) //nolint:gosec // compiles local test wrapper binary in TempDir
		if output, err := build.CombinedOutput(); err != nil {
			t.Fatalf("build argv-zero wrapper: %v: %s", err, output)
		}
		return binary
	}
	outer := wrapper(wrapper(actualCLI))
	stable := filepath.Join(t.TempDir(), "albedo")
	if err := os.Symlink(outer, stable); err != nil {
		t.Fatal(err)
	}
	suite.cli = stable
	t.Cleanup(func() { suite.cli = actualCLI })
	cli(t, "web", "--no-open", "--port", "0", "--allow", network, "--save")
	record := func() webui.Manifest {
		t.Helper()
		data, err := os.ReadFile(filepath.Join(suite.home, "web.json"))
		if err != nil {
			t.Fatal(err)
		}
		var manifest webui.Manifest
		if err := json.Unmarshal(data, &manifest); err != nil {
			t.Fatal(err)
		}
		return manifest
	}
	first := record()
	if !slices.Equal(first.Allow, []string{network}) {
		t.Fatalf("service ignored saved networks: %+v", first)
	}
	checkWebAPI(t, first.URL, http.StatusUnauthorized)
	cli(t, "web", "--no-open")
	if record().PID != first.PID {
		t.Fatal("bare start duplicated the web server")
	}
	checkPage := func() {
		t.Helper()
		req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, record().URL, nil)
		if err != nil {
			t.Fatal(err)
		}
		response, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = response.Body.Close() }()
		body, err := io.ReadAll(response.Body)
		if err != nil || !strings.Contains(string(body), "web login service fixture") {
			t.Fatalf("service did not serve its configured dist: %s %v", body, err)
		}
	}
	checkPage()
	cli(t, "web", "--stop")
	if webui.ManifestAlive(first) {
		t.Fatal("manager stop left the web server running")
	}
	cli(t, "web", "--no-open")
	if record().PID == first.PID {
		t.Fatal("start after stop did not launch a new managed process")
	}
	oldKey, err := os.ReadFile(filepath.Join(suite.home, "web-key"))
	if err != nil {
		t.Fatal(err)
	}
	cli(t, "web", "--new-link", "--no-open")
	newKey, err := os.ReadFile(filepath.Join(suite.home, "web-key"))
	if err != nil || string(newKey) == string(oldKey) {
		t.Fatalf("managed new-link did not rotate the key: %v", err)
	}
	checkPage()
	statePath := filepath.Join(suite.home, "web-service-stub.json")
	data, err := os.ReadFile(statePath) //nolint:gosec // reads service stub state in hermetic e2e home
	if err != nil {
		t.Fatal(err)
	}
	var state struct {
		Path string `json:"path"`
	}
	if decodeErr := json.Unmarshal(data, &state); decodeErr != nil {
		t.Fatal(decodeErr)
	}
	definition, err := os.ReadFile(state.Path)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(definition), "/nix/store/stale-default") {
		t.Fatal("service pinned a package-provided store default")
	}
	if !strings.Contains(string(definition), stable) || strings.Contains(string(definition), actualCLI) {
		t.Fatalf("service pinned the wrapper target instead of its stable link: %s", definition)
	}
	if !strings.Contains(filepath.Base(state.Path), ".web-") {
		t.Fatalf("web did not get a separate service: %s", state.Path)
	}
	cli(t, "web", "--save")
	for _, path := range []string{state.Path, statePath, filepath.Join(suite.home, "web.json")} {
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatalf("forget left %s: %v", path, err)
		}
	}
}

func TestWebServiceCommands(t *testing.T) {
	loginManager(t)
	dist := t.TempDir()
	if err := os.WriteFile(filepath.Join(dist, "index.html"), []byte("web service fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	suite.env = append(suite.env, "ALBEDO_WEB_DIST="+dist)
	if runtime.GOOS == "linux" {
		fault := filepath.Join(suite.home, "service-stub-fail")
		if err := os.WriteFile(fault, nil, 0600); err != nil {
			t.Fatal(err)
		}
		_, _, installErr := runCLI("web", "install", "--port", "0")
		if err := os.Remove(fault); err != nil {
			t.Fatal(err)
		}
		if installErr == nil {
			t.Fatal("install succeeded with unavailable service manager")
		}
	}
	keyPath := filepath.Join(suite.home, "web-key")
	previousKey, readErr := os.ReadFile(keyPath) //nolint:gosec // reads e2e suite web-key in test home
	if readErr == nil {
		t.Cleanup(func() {
			if err := os.WriteFile(keyPath, previousKey, 0o600); err != nil { //nolint:gosec // restores e2e suite web-key in test home
				t.Error(err)
			}
		})
		if err := os.Remove(keyPath); err != nil {
			t.Fatal(err)
		}
	} else if !os.IsNotExist(readErr) {
		t.Fatal(readErr)
	}
	cli(t, "web", "install", "--port", "0")
	t.Cleanup(func() { cli(t, "web", "uninstall") })
	status := func() (int, string) {
		t.Helper()
		var data struct {
			State string
			PID   int
		}
		if err := json.Unmarshal([]byte(cli(t, "web", "status", "--json")), &data); err != nil {
			t.Fatal(err)
		}
		return data.PID, data.State
	}
	original, _ := status()
	if original == 0 {
		t.Fatal("installed web gateway did not start")
	}
	record := func() webui.Manifest {
		t.Helper()
		manifest, err := webui.ReadManifest(filepath.Join(suite.home, "web.json"))
		if err != nil {
			t.Fatal(err)
		}
		return manifest
	}
	startKeyless := func() webui.Manifest {
		t.Helper()
		link := cli(t, "web", "--no-open")
		manifest := record()
		if !strings.Contains(link, manifest.URL) || strings.Contains(link, "?key=") {
			t.Fatal("keyless service did not print a plain link for its listener")
		}
		if _, err := os.Stat(keyPath); !os.IsNotExist(err) {
			t.Fatalf("keyless service created a sign-in key: %v", err)
		}
		checkWebAPI(t, manifest.URL, http.StatusOK)
		return manifest
	}
	startKeyless()
	cli(t, "web", "install", "--port", "0")
	if pid, _ := status(); pid != original {
		t.Fatal("refresh replaced the running gateway")
	}
	serviceEnv := suite.env
	suite.env = append(slices.Clone(serviceEnv), "ALBEDO_WEB_NO_AUTH=true")
	cli(t, "web", "install", "--no-auth=false")
	suite.env = serviceEnv
	authenticated := record()
	if original == authenticated.PID {
		t.Fatal("install kept the running process after changing authentication")
	}
	checkWebAPI(t, authenticated.URL, http.StatusUnauthorized)
	cli(t, "web", "--stop")
	if err := os.Remove(keyPath); err != nil {
		t.Fatal(err)
	}
	suite.env = append(suite.env, "ALBEDO_WEB_DIST=")
	addresses, err := webui.NetworkAddresses()
	if err != nil {
		t.Fatal(err)
	}
	var lc net.ListenConfig
	fallback, err := lc.Listen(t.Context(), "tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = fallback.Close() }()
	install := []string{"web", "install", "--port", strconv.Itoa(fallback.Addr().(*net.TCPAddr).Port), "--no-auth", "--bind-url"}
	if len(addresses) > 0 {
		install = append(install, "http://0.0.0.0:0", "--allow", addresses[0]+"/32")
	} else {
		install = append(install, "http://127.0.0.1:0")
	}
	cli(t, install...)
	cli(t, "web", "install")
	if pid, state := status(); pid != 0 || state == "active" || state == "running" {
		t.Fatal("refresh started a stopped gateway")
	}
	manifest := startKeyless()
	if len(addresses) > 0 {
		checkWebAPI(t, "http://"+net.JoinHostPort(addresses[0], strconv.Itoa(manifest.Port)), http.StatusOK)
	}
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, manifest.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	response, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = response.Body.Close() }()
	body, err := io.ReadAll(response.Body)
	// The gateway adds its marker to the page, so the fixture is part of the body.
	if err != nil || !strings.Contains(string(body), "web service fixture") {
		t.Fatalf("refreshed service lost its configured web assets: %v", err)
	}
	cli(t, "web", "uninstall")
	if pid, state := status(); pid != 0 || state != "" {
		t.Fatal("uninstall left a registration")
	}
}

func TestDeclaredWebRegistrationCannotBeReplacedByCLI(t *testing.T) {
	userHome := t.TempDir()
	home := filepath.Join(userHome, ".albedo")
	configHome := filepath.Join(userHome, ".config")
	path := filepath.Join(configHome, "systemd", "user", "albedo-web.service")
	if runtime.GOOS == "darwin" {
		path = filepath.Join(userHome, "Library", "LaunchAgents", "systems.albedo.web.plist")
	}
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	const original = "externally declared"
	if err := os.WriteFile(path, []byte(original), 0600); err != nil {
		t.Fatal(err)
	}
	for _, action := range []string{"install", "uninstall", "--save"} {
		cmd := exec.CommandContext(t.Context(), suite.cli, "web", action) //nolint:gosec // invokes compiled e2e CLI binary with fixed subcommand args
		cmd.Env = append(slices.Clone(suite.env), "HOME="+userHome, "XDG_CONFIG_HOME="+configHome, "ALBEDO_HOME="+home)
		if out, err := cmd.CombinedOutput(); err == nil || !strings.Contains(string(out), "another tool manages") {
			t.Fatalf("%s: %s (%v)", action, out, err)
		}
	}
	data, err := os.ReadFile(path) //nolint:gosec // reads test service file in TempDir
	if err != nil || string(data) != original {
		t.Fatalf("web registration changed: %q (%v)", data, err)
	}
}
