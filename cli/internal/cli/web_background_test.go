// --new-link relaunches a background server from web.json, so the argv it
// builds must carry every option that started it: a tailnet-https server that
// came back as --public-url would be rejected by cobra (the flags are
// exclusive), a lost --local would share it with the tailnet, and a lost --allow
// would close it to the devices it was opened to. The same file pins what a
// second albedo web does against a recorded server: attach with the same
// options, refuse different ones, and treat --allow as a set; and the links it
// prints for a published origin. e2e/web_test.py covers one round trip;
// these cover every combination of options without spawning a server each.
package cli

import (
	"bytes"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"

	"albedo/cli/internal/config"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
)

func TestServeArgsCarryTheOptions(t *testing.T) {
	for _, test := range []struct {
		name    string
		options webui.Options
		want    []string
	}{
		{
			name:    "loopback",
			options: webui.Options{Port: 4317},
			want:    []string{"--serve", "--no-open", "--port", "4317"},
		},
		{
			name:    "this machine only",
			options: webui.Options{Port: 4317, Local: true},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--local"},
		},
		{
			name:    "shared with networks",
			options: webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8", "100.64.0.0/10"}},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--allow", "10.0.0.0/8", "--allow", "100.64.0.0/10"},
		},
		{
			name:    "shared and published",
			options: webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8"}, Public: "https://albedo.example"},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--allow", "10.0.0.0/8", "--public-url", "https://albedo.example"},
		},
		{
			name:    "declared proxy",
			options: webui.Options{Port: 4317, Public: "https://albedo.example:443"},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--public-url", "https://albedo.example"},
		},
		{
			name:    "tailnet https",
			options: webui.Options{Port: 4317, Public: "https://albedo.example.ts.net", TailnetHTTPS: true},
			want:    []string{"--serve", "--no-open", "--port", "4317", "--tailnet-https"},
		},
		{
			name:    "an origin that no longer parses",
			options: webui.Options{Port: 4317, Public: "ftp://albedo.example"},
			want:    []string{"--serve", "--no-open", "--port", "4317"},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			if args := serveArgs(test.options); !slices.Equal(args, test.want) {
				t.Errorf("serveArgs(%+v) = %q, want %q", test.options, args, test.want)
			}
		})
	}
}

func TestBackgroundWebAttachesToTheRecordedOrigin(t *testing.T) {
	const public = "https://albedo.example.ts.net"
	recordedWeb(t, webui.Options{Port: 4317, Public: public})
	var out bytes.Buffer
	streams := Streams{In: strings.NewReader(""), Out: &out, Err: io.Discard}
	if err := ExecuteComponent(t.Context(), WebRoot, []string{"--port", "4317"}, Dependencies{}, streams); err != nil {
		t.Fatal(err)
	}
	key, err := os.ReadFile(webui.KeyPath())
	if err != nil {
		t.Fatal(err)
	}
	if want := public + "/?key=" + string(key); !strings.Contains(out.String(), want) {
		t.Errorf("printed %q, want %q", out.String(), want)
	}
}

func TestBackgroundWebTreatsAllowedNetworksAsASet(t *testing.T) {
	recordedWeb(t, webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8", "100.64.0.0/10"}})
	streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
	args := []string{
		"--allow", "100.64.0.0/10",
		"--allow", "10.0.0.0",
		"--allow", "100.64.0.0/10",
	}
	if err := ExecuteComponent(t.Context(), WebRoot, args, Dependencies{}, streams); err != nil {
		t.Fatalf("the same networks in another order conflicted: %v", err)
	}
}

func TestBackgroundWebRefusesDifferentOptions(t *testing.T) {
	recordedWeb(t, webui.Options{Port: 4317})
	streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
	err := ExecuteComponent(t.Context(), WebRoot, []string{"--port", "5000"}, Dependencies{}, streams)
	if !errors.Is(err, errDifferentOptions) {
		t.Fatalf("a different port returned %v", err)
	}
	if kept, err := webui.ReadManifest(webui.ManifestPath()); err != nil || kept.PID != os.Getpid() || kept.Port != 4317 {
		t.Fatalf("web.json after the refusal: %+v, %v", kept, err)
	}
}

// A new link after an unclean exit restarts from web.json, but what the
// command selected must win over what the dead gateway recorded.
func TestRelaunchKeepsTheCommandsSelections(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	keyless := true
	recorded := webui.Options{Port: 4317, Allow: []string{"0.0.0.0/0"}, BindURL: "http://0.0.0.0:4317", NoAuthOverride: &keyless}
	command := newWeb(Dependencies{})
	if err := command.ParseFlags([]string{"--new-link", "--no-auth=false", "--local", "--bind-url", "http://127.0.0.1:4317"}); err != nil {
		t.Fatal(err)
	}
	selection, err := webGatewaySelection(command, true)
	if err != nil {
		t.Fatal(err)
	}
	// The recorded gateway listened on every address without sign-in.
	wide := webui.Manifest{Options: recorded, Listen: "0.0.0.0"}
	got := relaunchOptions(command, wide, webui.Options{Port: 4317, Local: true}, selection)
	if !got.Local || len(got.Allow) != 0 || got.BindURL != "http://127.0.0.1:4317" || got.NoAuthOverride == nil || *got.NoAuthOverride {
		t.Fatalf("relaunch options %+v", got)
	}
	if err := validateWebListener(got); err != nil {
		t.Fatal(err)
	}

	// Without explicit selections the recorded gateway comes back as it was.
	command = newWeb(Dependencies{})
	if err := command.ParseFlags([]string{"--new-link"}); err != nil {
		t.Fatal(err)
	}
	if selection, err = webGatewaySelection(command, true); err != nil {
		t.Fatal(err)
	}
	got = relaunchOptions(command, wide, webui.Options{Port: 4317}, selection)
	if !slices.Equal(serveArgs(got), serveArgs(recorded)) {
		t.Fatalf("relaunch %q, recorded %q", serveArgs(got), serveArgs(recorded))
	}
}

// A no-auth choice made for a loopback gateway must not follow it onto a wider
// listener: the install refresh, the --save path and --new-link all start from
// the previous options and apply what the command changed.
func TestAnInheritedNoAuthStaysOnLoopback(t *testing.T) {
	keyless := true
	loopback := webui.Options{Port: 4317, BindURL: "http://127.0.0.1:4317", NoAuthOverride: &keyless}
	local := webui.Options{Port: 4317, Local: true, NoAuthOverride: &keyless}
	installed := webui.Options{Port: 4317, NoAuthOverride: &keyless}
	wide := webui.Options{Port: 4317, BindURL: "http://0.0.0.0:4317", Allow: []string{"10.0.0.0/8"}, NoAuthOverride: &keyless}
	widen := func(previous webui.Options, change func(*webui.Options)) webui.Options {
		next := previous
		change(&next)
		return next
	}
	given := webSelection{config.WebGateway{NoAuth: &keyless}}
	for _, test := range []struct {
		name               string
		previous, options  webui.Options
		selection          webSelection
		keepsTheNoAuthMode bool
	}{
		{"refresh onto every address", loopback, widen(loopback, func(o *webui.Options) { o.BindURL = "http://0.0.0.0:4317" }), webSelection{}, false},
		{"save with networks", installed, widen(installed, func(o *webui.Options) { o.Allow = []string{"10.0.0.0/8"} }), webSelection{}, false},
		{"local gateway shared", local, widen(local, func(o *webui.Options) { o.Local, o.Allow = false, []string{"10.0.0.0/8"} }), webSelection{}, false},
		{"local gateway published", local, widen(local, func(o *webui.Options) { o.Local, o.TailnetHTTPS = false, true }), webSelection{}, false},
		{"explicit no-auth onto every address", loopback, widen(loopback, func(o *webui.Options) { o.BindURL = "http://0.0.0.0:4317" }), given, true},
		{"loopback on another port", loopback, widen(loopback, func(o *webui.Options) { o.Port, o.BindURL = 5000, "http://127.0.0.1:5000" }), webSelection{}, true},
		{"wide gateway unchanged", wide, wide, webSelection{}, true},
		{"installed gateway on another port", installed, widen(installed, func(o *webui.Options) { o.Port = 5000 }), webSelection{}, true},
	} {
		t.Run(test.name, func(t *testing.T) {
			got := test.options
			limitInheritedNoAuth(test.previous, &got, test.selection)
			if explicitlyKeyless(got) != test.keepsTheNoAuthMode {
				t.Fatalf("no-auth override %v, want kept %v", got.NoAuthOverride, test.keepsTheNoAuthMode)
			}
		})
	}

	// --new-link after an unclean exit applies the same rule to the recorded
	// gateway.
	t.Setenv("ALBEDO_HOME", t.TempDir())
	for _, test := range []struct {
		args []string
		kept bool
	}{
		{[]string{"--new-link", "--bind-url", "http://0.0.0.0:4317"}, false},
		{[]string{"--new-link", "--allow", "10.0.0.0/8"}, false},
		{[]string{"--new-link", "--no-auth", "--bind-url", "http://0.0.0.0:4317"}, true},
		{[]string{"--new-link"}, true},
	} {
		command := newWeb(Dependencies{})
		if err := command.ParseFlags(test.args); err != nil {
			t.Fatal(err)
		}
		selection, err := webGatewaySelection(command, true)
		if err != nil {
			t.Fatal(err)
		}
		requested := webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8"}}
		selection.apply(&requested)
		got := relaunchOptions(command, webui.Manifest{Options: local, Listen: "127.0.0.1"}, requested, selection)
		if explicitlyKeyless(got) != test.kept {
			t.Errorf("%q relaunched with no-auth override %v, want kept %v", test.args, got.NoAuthOverride, test.kept)
		}
	}
}

// A tailnet-https gateway that died without cleaning up leaves its handler on
// the recorded port. A relaunch that stops publishing on the tailnet must
// release it and drop the https origin that came from it.
func TestARelaunchOffTheTailnetReleasesItsHandler(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	recorded := webui.Options{Port: 4317, TailnetHTTPS: true, Public: "https://albedo.example.ts.net"}
	for _, test := range []struct {
		args          []string
		public        string
		tailnet, stay bool
	}{
		{args: []string{"--new-link", "--local"}},
		{args: []string{"--new-link", "--tailnet-https=false"}},
		{args: []string{"--new-link", "--public-url", "https://albedo.example"}, public: "https://albedo.example"},
		{args: []string{"--new-link", "--port", "5000"}, public: recorded.Public, tailnet: true},
		{args: []string{"--new-link"}, public: recorded.Public, tailnet: true, stay: true},
	} {
		command := newWeb(Dependencies{})
		if err := command.ParseFlags(test.args); err != nil {
			t.Fatal(err)
		}
		selection, err := webGatewaySelection(command, true)
		if err != nil {
			t.Fatal(err)
		}
		requested := webui.Options{Port: 4317}
		requested.Local, _ = command.Flags().GetBool("local")
		requested.Port, _ = command.Flags().GetInt("port")
		if public, _ := command.Flags().GetString("public-url"); public != "" {
			requested.Public = public
		}
		got := relaunchOptions(command, webui.Manifest{Options: recorded, Listen: "127.0.0.1"}, requested, selection)
		if got.Public != test.public || got.TailnetHTTPS != test.tailnet {
			t.Errorf("%q relaunched with public %q tailnet %v, want %q %v", test.args, got.Public, got.TailnetHTTPS, test.public, test.tailnet)
		}
		if staleTailnet(recorded, got) == test.stay {
			t.Errorf("%q: releases the recorded handler %v, want %v", test.args, !test.stay, test.stay)
		}
	}
}

// --new-link revokes the stored key even while a keyless gateway serves, and
// leaves that gateway running.
func TestNewLinkRevokesTheKeyBehindAKeylessGateway(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	gateway := exec.Command("sleep", "60")
	if err := gateway.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = gateway.Process.Kill(); _ = gateway.Wait() })
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {}))
	t.Cleanup(backend.Close)
	manifest := webui.Manifest{Options: webui.Options{Port: 4317}, PID: gateway.Process.Pid, URL: backend.URL, NoAuth: true}
	if err := webui.WriteManifest(webui.ManifestPath(), manifest); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(webui.KeyPath(), []byte(strings.Repeat("ab", 24)), 0o600); err != nil {
		t.Fatal(err)
	}
	streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
	if err := ExecuteComponent(t.Context(), WebRoot, []string{"--new-link", "--no-open"}, Dependencies{}, streams); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(webui.KeyPath()); !os.IsNotExist(err) {
		t.Fatalf("the old key survived: %v", err)
	}
	if err := gateway.Process.Signal(syscall.Signal(0)); err != nil {
		t.Fatalf("the keyless gateway was stopped: %v", err)
	}
	if _, err := os.Stat(filepath.Join(os.Getenv("ALBEDO_HOME"), "web.log")); err == nil {
		t.Fatal("a replacement gateway was started")
	}
}

// recordedWeb writes a live-looking web.json and key, so the real web command
// takes the attach path instead of spawning a child.
func recordedWeb(t *testing.T, options webui.Options) {
	t.Helper()
	t.Setenv("ALBEDO_HOME", t.TempDir())
	secret := webui.NewGatewaySecret()
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == webui.IdentityPath {
			webui.AnswerIdentity(w, r, secret, os.Getpid())
		}
	}))
	t.Cleanup(backend.Close)
	manifest := webui.Manifest{Options: options, PID: os.Getpid(), URL: backend.URL, Secret: secret}
	if err := webui.WriteManifest(webui.ManifestPath(), manifest); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(webui.KeyPath(), []byte(strings.Repeat("ab", 24)), 0o600); err != nil {
		t.Fatal(err)
	}
}

// TestPrintWebLinks pins the links a published server prints: a tailnet https
// origin must not be followed by the direct http tailnet links, which lose the
// secure context, while a proxy on another host keeps them.
func TestPrintWebLinks(t *testing.T) {
	for _, test := range []struct {
		name, public string
		want, absent []string
	}{
		{
			name:   "tailnet https",
			public: "https://albedo.example.ts.net",
			want:   []string{"serving at https://albedo.example.ts.net/?key=key", "on the network: http://10.0.0.5:4317/?key=key"},
			absent: []string{"http://albedo.example.ts.net", "http://100.104.2.22"},
		},
		{
			name:   "another proxy",
			public: "https://public.example",
			want:   []string{"serving at https://public.example/?key=key", "on your tailnet: http://albedo.example.ts.net:4317/?key=key"},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			command := &cobra.Command{}
			var out bytes.Buffer
			command.SetOut(&out)
			manifest := webui.Manifest{
				Options:   webui.Options{Port: 4317, Public: test.public},
				Names:     []string{"albedo.example.ts.net", "albedo"},
				Addresses: []string{"100.104.2.22", "10.0.0.5"},
			}
			if err := printWebLinks(command, Dependencies{}, "key", manifest, true); err != nil {
				t.Fatal(err)
			}
			for _, want := range test.want {
				if !strings.Contains(out.String(), want) {
					t.Errorf("missing %q in %q", want, out.String())
				}
			}
			for _, absent := range test.absent {
				if strings.Contains(out.String(), absent) {
					t.Errorf("printed %q in %q", absent, out.String())
				}
			}
		})
	}
}
