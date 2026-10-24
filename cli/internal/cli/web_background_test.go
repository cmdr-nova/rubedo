// --new-link relaunches a background server from web.json, so the argv it
// builds must carry every option that started it: a tailnet-https server that
// came back as --public-url would be rejected by cobra (the flags are
// exclusive), a lost --local would share it with the tailnet, and a lost --allow
// would close it to the devices it was opened to. The same file pins what a
// second albedo web does against a recorded server: attach with the same
// options, refuse different ones, and treat --allow as a set. Spawning the
// detached child and a tailnet is not something the E2E suites reach. It also
// pins the printed links: a tailnet https origin must not be followed by the
// direct http tailnet link, which loses the secure context.
package cli

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"testing"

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
			want:    []string{"web", "--serve", "--no-open", "--port", "4317"},
		},
		{
			name:    "this machine only",
			options: webui.Options{Port: 4317, Local: true},
			want:    []string{"web", "--serve", "--no-open", "--port", "4317", "--local"},
		},
		{
			name:    "shared with networks",
			options: webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8", "100.64.0.0/10"}},
			want:    []string{"web", "--serve", "--no-open", "--port", "4317", "--allow", "10.0.0.0/8", "--allow", "100.64.0.0/10"},
		},
		{
			name:    "shared and published",
			options: webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8"}, Public: "https://albedo.example"},
			want:    []string{"web", "--serve", "--no-open", "--port", "4317", "--allow", "10.0.0.0/8", "--public-url", "https://albedo.example"},
		},
		{
			name:    "declared proxy",
			options: webui.Options{Port: 4317, Public: "https://albedo.example:443"},
			want:    []string{"web", "--serve", "--no-open", "--port", "4317", "--public-url", "https://albedo.example"},
		},
		{
			name:    "tailnet https",
			options: webui.Options{Port: 4317, Public: "https://albedo.example.ts.net", TailnetHTTPS: true},
			want:    []string{"web", "--serve", "--no-open", "--port", "4317", "--tailnet-https"},
		},
		{
			name:    "an origin that no longer parses",
			options: webui.Options{Port: 4317, Public: "ftp://albedo.example"},
			want:    []string{"web", "--serve", "--no-open", "--port", "4317"},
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
	if err := Execute(t.Context(), []string{"web", "--port", "4317"}, Dependencies{}, streams); err != nil {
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
		"web",
		"--allow", "100.64.0.0/10",
		"--allow", "10.0.0.0",
		"--allow", "100.64.0.0/10",
	}
	if err := Execute(t.Context(), args, Dependencies{}, streams); err != nil {
		t.Fatalf("the same networks in another order conflicted: %v", err)
	}
}

func TestBackgroundWebRefusesDifferentOptions(t *testing.T) {
	recordedWeb(t, webui.Options{Port: 4317})
	streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
	err := Execute(t.Context(), []string{"web", "--port", "5000"}, Dependencies{}, streams)
	if err == nil || !strings.Contains(err.Error(), "different options") {
		t.Fatalf("a different port returned %v", err)
	}
}

// recordedWeb writes a live-looking web.json and key, so the real web command
// takes the attach path instead of spawning a child.
func recordedWeb(t *testing.T, options webui.Options) {
	t.Helper()
	t.Setenv("ALBEDO_HOME", t.TempDir())
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	t.Cleanup(backend.Close)
	manifest := webui.Manifest{Options: options, PID: os.Getpid(), URL: backend.URL}
	if err := webui.WriteManifest(webui.ManifestPath(), manifest); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(webui.KeyPath(), []byte(strings.Repeat("ab", 24)), 0o600); err != nil {
		t.Fatal(err)
	}
}

// TestPrintWebLinksOmitsTheDirectTailnetLink pins the tailnet link under
// --tailnet-https: the public origin is the tailnet name, so the direct
// http://name:port link and its 100.64/10 address are the same tailnet over an
// insecure origin. Printing them sends people to a page whose notifications
// and clipboard do not work.
func TestPrintWebLinksOmitsTheDirectTailnetLink(t *testing.T) {
	public, err := webui.ParseOrigin("https://albedo.example.ts.net")
	if err != nil {
		t.Fatal(err)
	}
	command := &cobra.Command{}
	var out bytes.Buffer
	command.SetOut(&out)
	if err := printWebLinks(command, Dependencies{}, "key", "4317", []string{"albedo.example.ts.net", "albedo"}, []string{"100.104.2.22", "10.0.0.5"}, public, true); err != nil {
		t.Fatal(err)
	}
	got := out.String()
	if !strings.Contains(got, "https://albedo.example.ts.net/?key=key") {
		t.Errorf("no secure link: %q", got)
	}
	if strings.Contains(got, "http://albedo.example.ts.net") {
		t.Errorf("printed the direct tailnet name: %q", got)
	}
	if strings.Contains(got, "http://100.104.2.22") {
		t.Errorf("printed the direct tailnet address: %q", got)
	}
	if !strings.Contains(got, "http://10.0.0.5:4317/?key=key") {
		t.Errorf("lost the shared network link: %q", got)
	}
}

// TestPrintWebLinksKeepsTheDirectTailnetForACustomOrigin pins the other side:
// a proxy on another host does not cover the tailnet's own http listener.
func TestPrintWebLinksKeepsTheDirectTailnetForACustomOrigin(t *testing.T) {
	public, err := webui.ParseOrigin("https://public.example")
	if err != nil {
		t.Fatal(err)
	}
	command := &cobra.Command{}
	var out bytes.Buffer
	command.SetOut(&out)
	if err := printWebLinks(command, Dependencies{}, "key", "4317", []string{"albedo.example.ts.net"}, []string{"100.104.2.22"}, public, true); err != nil {
		t.Fatal(err)
	}
	got := out.String()
	if !strings.Contains(got, "https://public.example/?key=key") {
		t.Errorf("no public link: %q", got)
	}
	if !strings.Contains(got, "on your tailnet: http://albedo.example.ts.net:4317/?key=key") {
		t.Errorf("lost the direct tailnet link: %q", got)
	}
}
