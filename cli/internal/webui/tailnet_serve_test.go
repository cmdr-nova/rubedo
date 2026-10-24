package webui

import (
	"context"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

// The tailnet serve lifecycle edits tailscale's own config. The E2E suites do
// not run tailscale, so these tests drive Claim and Release through a fake CLI.

func TestClassifyRoot(t *testing.T) {
	target := loopbackTarget(4317)
	for _, test := range []struct {
		name    string
		status  string
		want    rootState
		wantErr bool
	}{
		{name: "nothing published", status: "{}", want: rootFree{}},
		{name: "already ours", status: oursConfig(target), want: rootOurs{hostport: "albedo.example.ts.net:443"}},
		{
			name:   "ours beside an unknown key",
			status: `{"TCP":{"443":{"HTTPS":true}},"Web":{"albedo.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:4317"}}}},"SomethingNew":{}}`,
			want:   rootBusy{published: []string{"SomethingNew"}},
		},
		{
			name:   "a port that merely starts the same",
			status: `{"Web":{"albedo.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:43170"}}}}}`,
			want:   rootBusy{published: []string{"albedo.example.ts.net:443"}},
		},
		{
			name:   "a handler beside the root",
			status: `{"Web":{"albedo.example.ts.net:443":{"Handlers":{"/foo":{"Proxy":"http://127.0.0.1:4317"}}}}}`,
			want:   rootBusy{published: []string{"albedo.example.ts.net:443"}},
		},
		{
			name:   "every other published thing",
			status: `{"TCP":{"10000":{"TCPForward":"127.0.0.1:22"}},"Web":{"other.example.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:4317"}}}},"Services":{"svc:443":{}},"AllowFunnel":{"host:443":true},"Foreground":{"session":{}}}`,
			want:   rootBusy{published: []string{"foreground:session", "funnel:host:443", "other.example.ts.net:8443", "svc:443", "tcp:10000"}},
		},
		{name: "a text status", status: "No serve config\n", wantErr: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			state, err := classifyRoot([]byte(test.status), target)
			if test.wantErr {
				if err == nil {
					t.Fatalf("classifyRoot(%q) = %#v, want an error", test.status, state)
				}
				return
			}
			if err != nil {
				t.Fatalf("classifyRoot: %v", err)
			}
			if !reflect.DeepEqual(state, test.want) {
				t.Errorf("state = %#v, want %#v", state, test.want)
			}
		})
	}
}

func oursConfig(target string) string {
	return fmt.Sprintf(`{"TCP":{"443":{"HTTPS":true}},"Web":{"albedo.example.ts.net:443":{"Handlers":{"/":{"Proxy":"%s"}}}}}`, target)
}

const busyConfig = `{"Web":{"other.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8080"}}}}}`

// fakeTailscale answers tailscale commands from state.
type fakeTailscale struct {
	state       string
	doesNotKeep bool
	// cancel interrupts the Claim after it creates the handler, as Ctrl-C does.
	cancel context.CancelFunc
}

func (f *fakeTailscale) run(ctx context.Context, args ...string) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	switch args[1] {
	case "status":
		return f.state, nil
	case "--bg":
		if !f.doesNotKeep {
			f.state = oursConfig(args[3])
		}
		if f.cancel != nil {
			f.cancel()
		}
		return "", nil
	case "--https=443":
		f.state = "{}"
		return "", nil
	}
	return "", fmt.Errorf("unexpected tailscale %v", args)
}

func TestServeClaim(t *testing.T) {
	target := loopbackTarget(4317)
	for _, test := range []struct {
		name        string
		state       string
		doesNotKeep bool
		abort       bool
		wantOrigin  string
		wantErr     string
		wantState   string
	}{
		{
			name:       "reuses the existing handler",
			state:      oursConfig(target),
			wantOrigin: "https://albedo.example.ts.net",
			wantState:  oursConfig(target),
		},
		{
			name:       "creates and rereads",
			state:      "{}",
			wantOrigin: "https://albedo.example.ts.net",
			wantState:  oursConfig(target),
		},
		{
			name:        "reports a handler it could not keep",
			state:       "{}",
			doesNotKeep: true,
			wantErr:     "did not keep",
			wantState:   "{}",
		},
		{
			name:      "refuses another handler",
			state:     busyConfig,
			wantErr:   "other.example.ts.net:443",
			wantState: busyConfig,
		},
		{
			name:      "removes the handler it created when the start is aborted",
			state:     "{}",
			abort:     true,
			wantErr:   "did not keep",
			wantState: "{}",
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			ctx := context.Background()
			var cancel context.CancelFunc
			if test.abort {
				ctx, cancel = context.WithCancel(ctx)
				defer cancel()
			}
			fake := &fakeTailscale{state: test.state, doesNotKeep: test.doesNotKeep, cancel: cancel}
			origin, err := newServe(4317, fake.run).Claim(ctx)
			if test.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), test.wantErr) {
					t.Fatalf("Claim() error = %v, want %q", err, test.wantErr)
				}
			} else if err != nil {
				t.Fatal(err)
			} else if got := origin.String(); got != test.wantOrigin {
				t.Errorf("origin = %q, want %q", got, test.wantOrigin)
			}
			if fake.state != test.wantState {
				t.Errorf("state = %q, want %q", fake.state, test.wantState)
			}
		})
	}
}

func TestCanServeHTTPS(t *testing.T) {
	for _, test := range []struct {
		name   string
		status string
		want   bool
	}{
		{
			name:   "exact domain",
			status: `{"BackendState":"Running","Self":{"DNSName":"Albedo.Example.ts.net."},"CertDomains":["albedo.example.ts.net"]}`,
			want:   true,
		},
		{
			name:   "wildcard domain",
			status: `{"BackendState":"Running","Self":{"DNSName":"albedo.example.ts.net."},"CertDomains":["*.example.ts.net"]}`,
			want:   true,
		},
		{
			name:   "wildcard covers one label",
			status: `{"BackendState":"Running","Self":{"DNSName":"a.b.example.ts.net."},"CertDomains":["*.example.ts.net"]}`,
			want:   false,
		},
		{
			name:   "another name",
			status: `{"BackendState":"Running","Self":{"DNSName":"albedo.example.ts.net."},"CertDomains":["other.example.ts.net"]}`,
			want:   false,
		},
		{
			name:   "empty certificate domains",
			status: `{"BackendState":"Running","Self":{"DNSName":"albedo.example.ts.net."},"CertDomains":[]}`,
			want:   false,
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			tailnet, ok := parseTailnet([]byte(test.status))
			if !ok {
				t.Fatalf("parseTailnet(%s) = false", test.status)
			}
			if got := tailnet.CanServeHTTPS(); got != test.want {
				t.Errorf("CanServeHTTPS() = %t, want %t", got, test.want)
			}
		})
	}
}

func TestServeRelease(t *testing.T) {
	target := loopbackTarget(4317)
	for _, test := range []struct {
		name      string
		state     string
		wantState string
	}{
		{
			name:      "removes its own handler",
			state:     oursConfig(target),
			wantState: "{}",
		},
		{
			name:      "leaves a replaced handler",
			state:     busyConfig,
			wantState: busyConfig,
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			fake := &fakeTailscale{state: test.state}
			if err := newServe(4317, fake.run).Release(context.Background()); err != nil {
				t.Fatal(err)
			}
			if fake.state != test.wantState {
				t.Errorf("state = %q, want %q", fake.state, test.wantState)
			}
		})
	}
}
