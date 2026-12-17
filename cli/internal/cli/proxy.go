package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/spf13/cobra"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/webui"
	"albedo/cli/internal/webui/proxyserver"
)

type proxyRunOptions struct {
	port         int
	allow        []string
	publicURL    string
	quiet        bool
	newKey       bool
	tailnetHTTPS bool
	foreground   bool
	serve        bool
	stopServer   bool
	save         bool
	service      bool
}

func newProxy(deps Dependencies) *cobra.Command {
	var opts proxyRunOptions
	command := &cobra.Command{Use: "proxy", Short: "serve your model providers through an OpenAI-compatible endpoint", Args: cobra.NoArgs, Long: `Serve the enabled proxy extension in the background; --stop stops it.
Use --foreground to serve in this terminal until Ctrl-C.
The daemon is found or started as for the terminal client. Keep the printed API key private.
Anyone with the key can list models and request chat completions through the proxy.

It serves this machine only unless --allow opens a network (same syntax as
albedo web). --allow 100.64.0.0/10 shares your tailnet; --tailnet-https also
publishes it through tailscale serve. --public-url names an existing reverse
proxy's origin.

Use --save with --allow to save networks and install or update the login service.
Use --save without --allow to clear saved networks and remove the CLI-installed
login service if present.`, RunE: func(cmd *cobra.Command, _ []string) error {
		return runProxy(cmd, deps, opts)
	}}
	command.Flags().BoolVar(&opts.service, "service", false, "supervised proxy server")
	_ = command.Flags().MarkHidden("service")
	command.Flags().BoolVar(&opts.foreground, "foreground", false, "serve in this terminal until interrupted")
	command.Flags().BoolVar(&opts.serve, "serve", false, "background proxy server")
	_ = command.Flags().MarkHidden("serve")
	command.Flags().BoolVar(&opts.stopServer, "stop", false, "stop the background proxy server")
	command.MarkFlagsMutuallyExclusive("foreground", "serve", "stop")
	command.Flags().IntVar(&opts.port, "port", 4318, "port to serve on; 0 picks a free one")
	command.Flags().StringArrayVar(&opts.allow, "allow", nil, "serve devices on this network (CIDR, or 10.0.0.0 for 10.0.0.0/8); repeatable")
	command.Flags().BoolVar(&opts.save, "save", false, "with --allow, save networks and install or update the login service. Without --allow, clear saved networks and remove the CLI-installed service.")
	command.Flags().StringVar(&opts.publicURL, "public-url", "", "origin a proxy in front serves this through (https://host), for links and requests")
	command.Flags().BoolVar(&opts.tailnetHTTPS, "tailnet-https", false, "serve https on your tailnet through tailscale serve, printing its https link")
	command.MarkFlagsMutuallyExclusive("public-url", "tailnet-https")
	command.Flags().BoolVar(&opts.quiet, "quiet", false, "omit per-request logs")
	command.Flags().BoolVar(&opts.newKey, "new-key", false, "replace the proxy API key, revoking the previous key")
	command.MarkFlagsMutuallyExclusive("stop", "new-key")
	command.MarkFlagsMutuallyExclusive("save", "foreground", "serve", "stop")
	return command
}

func runProxy(cmd *cobra.Command, deps Dependencies, opts proxyRunOptions) error {
	if opts.port < 0 || opts.port > 65535 {
		return errors.New("port must be between 0 and 65535")
	}
	networks, parseErr := proxyNetworks(opts.allow)
	if parseErr != nil {
		return parseErr
	}
	var public string
	if opts.publicURL != "" {
		origin, err := webui.ParseOrigin(opts.publicURL)
		if err != nil {
			return err
		}
		public = origin.String()
	}
	if !opts.foreground && !opts.serve {
		return backgroundProxy(cmd, deps, webui.Options{Port: opts.port, Allow: opts.allow, Public: public, TailnetHTTPS: opts.tailnetHTTPS}, opts.quiet, opts.newKey, opts.stopServer, opts.save)
	}
	return serveProxyForeground(cmd, deps, opts, networks, public)
}

func serveProxyForeground(cmd *cobra.Command, deps Dependencies, opts proxyRunOptions, networks []*net.IPNet, public string) error {
	lock, lockErr := serverLock("proxy")
	if lockErr != nil {
		return lockErr
	}
	defer func() { _ = lock.Close() }()
	if current, err := readProxyManifest(); err == nil && webui.ManifestAliveContext(cmd.Context(), current.Manifest) {
		return errors.New("albedo proxy is already running; run albedo proxy --stop first")
	}
	prepared, err := deps.Application.PrepareProxy(cmd.Context())
	if err != nil {
		return err
	}
	if !prepared.Enabled {
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "The proxy extension is off. Open /extensions in the terminal client and enable the proxy extension, then run albedo proxy again.")
		return err
	}
	allow, networks, key, err := resolveProxyStartupConfig(cmd.Context(), prepared.Connection, opts, networks)
	if err != nil {
		return err
	}
	logs, closeLogs, err := openProxyLogs(cmd, opts)
	if err != nil {
		return err
	}
	defer closeLogs()
	server := proxyserver.New(prepared.Connection, logs)
	bind, addresses, names, tailnet, err := bindProxyNetworks(cmd.Context(), server, allow, networks, opts.tailnetHTTPS)
	if err != nil {
		return err
	}
	listener, port, err := listenProxyTCP(cmd.Context(), bind, opts.port)
	if err != nil {
		return err
	}
	defer func() { _ = listener.Close() }()
	public, release, err := publishProxyOrigin(cmd, server, tailnet, port, opts.tailnetHTTPS, public)
	if err != nil {
		return err
	}
	defer release()
	manifest := proxyManifest{
		Port: port, Allow: allow, Public: public, TailnetHTTPS: opts.tailnetHTTPS, Names: names, Addresses: addresses, PID: os.Getpid(), URL: webui.Loopback(port).String(),
		Started: time.Now().UTC(), Quiet: opts.quiet, Providers: prepared.Providers, Unavailable: prepared.Unavailable,
	}
	return runPublishedProxy(cmd, listener, server, key, manifest, opts)
}

func resolveProxyStartupConfig(ctx context.Context, conn *daemon.Connection, opts proxyRunOptions, networks []*net.IPNet) ([]string, []*net.IPNet, string, error) {
	allow, networks, err := resolveProxyAllow(ctx, conn, opts.allow, networks)
	if err != nil {
		return nil, nil, "", err
	}
	key, err := proxyserver.LoadKey(opts.newKey)
	if err != nil {
		return nil, nil, "", err
	}
	return allow, networks, key, nil
}

func listenProxyTCP(ctx context.Context, bind string, port int) (net.Listener, int, error) {
	listener, err := listenProxy(ctx, bind, port)
	if err != nil {
		return nil, 0, err
	}
	tcpAddr, ok := listener.Addr().(*net.TCPAddr)
	if !ok {
		_ = listener.Close()
		return nil, 0, fmt.Errorf("unexpected proxy listener address %T", listener.Addr())
	}
	return listener, tcpAddr.Port, nil
}

func runPublishedProxy(cmd *cobra.Command, listener net.Listener, server *proxyserver.Server, key string, manifest proxyManifest, opts proxyRunOptions) error {
	// A proven stop request ends the proxy as SIGTERM would, where a
	// later albedo proxy --stop cannot hold its process by a handle.
	requested, requestStop := context.WithCancel(cmd.Context())
	defer requestStop()
	identity := &webui.Identity{Secret: webui.NewGatewaySecret(), PID: os.Getpid(), Stop: requestStop}
	manifest.Secret = identity.Secret
	if err := writeProxyManifest(manifest); err != nil {
		return err
	}
	defer removeOwnProxyManifest()
	if !opts.serve && !opts.service {
		printProxySummary(cmd.OutOrStdout(), key, manifest)
		_, _ = fmt.Fprintln(cmd.OutOrStdout(), "\nserving until ctrl-c")
	}
	return serveProxyHTTP(requested, listener, identity, server)
}

func resolveProxyAllow(ctx context.Context, conn *daemon.Connection, allow []string, networks []*net.IPNet) ([]string, []*net.IPNet, error) {
	settings, err := daemon.GetSettings(ctx, conn)
	if err != nil {
		return nil, nil, err
	}
	if len(allow) == 0 {
		allow = settings.UI.ProxyAllow
		networks, err = proxyNetworks(allow)
		if err != nil {
			return nil, nil, err
		}
	}
	return allow, networks, nil
}

func openProxyLogs(cmd *cobra.Command, opts proxyRunOptions) (io.Writer, func(), error) {
	if opts.quiet {
		return nil, func() {}, nil
	}
	if !opts.serve && !opts.service {
		return cmd.ErrOrStderr(), func() {}, nil
	}
	output, err := proxyserver.OpenLog()
	if err != nil {
		return nil, nil, err
	}
	return output, func() { _ = output.Close() }, nil
}

func bindProxyNetworks(ctx context.Context, server *proxyserver.Server, allow []string, networks []*net.IPNet, tailnetHTTPS bool) (string, []string, []string, webui.Tailnet, error) {
	bind := "127.0.0.1"
	var addresses, names []string
	tailnet, onTailnet := webui.Tailnet{}, false
	if len(networks) > 0 || tailnetHTTPS {
		tailnet, onTailnet = webui.CurrentTailnet(ctx)
	}
	if len(networks) > 0 {
		machine, err := webui.NetworkAddresses()
		if err != nil {
			return "", nil, nil, webui.Tailnet{}, err
		}
		addresses = server.Share(networks, machine)
		if len(addresses) == 0 {
			return "", nil, nil, webui.Tailnet{}, fmt.Errorf("this machine has no address in %s", strings.Join(allow, ", "))
		}
		bind = "0.0.0.0"
		if onTailnet && slices.ContainsFunc(addresses, func(a string) bool { return webui.TailscaleNetwork.Contains(net.ParseIP(a)) }) {
			names = tailnet.Names
			server.Answer(names...)
		}
	}
	return bind, addresses, names, tailnet, nil
}

func listenProxy(ctx context.Context, bind string, port int) (net.Listener, error) {
	var listenConfig net.ListenConfig
	if bind != "127.0.0.1" && port != 0 {
		probe, err := listenConfig.Listen(ctx, "tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
		if err != nil {
			return nil, fmt.Errorf("cannot listen on 127.0.0.1:%d (use --port to pick another): %w", port, err)
		}
		_ = probe.Close()
	}
	listener, err := listenConfig.Listen(ctx, "tcp", net.JoinHostPort(bind, strconv.Itoa(port)))
	if err != nil {
		return nil, fmt.Errorf("cannot listen on %s:%d (use --port to pick another): %w", bind, port, err)
	}
	return listener, nil
}

func publishProxyOrigin(cmd *cobra.Command, server *proxyserver.Server, tailnet webui.Tailnet, port int, tailnetHTTPS bool, public string) (string, func(), error) {
	release := func() {}
	if tailnetHTTPS {
		claim, err := tailnet.ServeHTTPS(port)
		if err != nil {
			return "", nil, err
		}
		origin, err := claim.Claim(cmd.Context())
		if err != nil {
			return "", nil, err
		}
		public = origin.String()
		release = func() { releaseTailnet(cmd, port) }
	}
	if public != "" {
		origin, err := webui.ParseOrigin(public)
		if err != nil {
			release()
			return "", nil, err
		}
		server.Publish(origin)
	}
	return public, release, nil
}

func removeOwnProxyManifest() {
	if current, err := readProxyManifest(); err == nil && current.PID == os.Getpid() {
		_ = os.Remove(proxyManifestPath())
	}
}

func serveProxyHTTP(requested context.Context, listener net.Listener, identity *webui.Identity, server *proxyserver.Server) error {
	ctx, stop := signal.NotifyContext(requested, os.Interrupt, syscall.SIGTERM)
	defer stop()
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == webui.IdentityPath {
			identity.ServeHTTP(w, r)
			return
		}
		server.ServeHTTP(w, r)
	})
	httpServer := &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second}
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.WithoutCancel(requested), 5*time.Second)
		defer cancel()
		if httpServer.Shutdown(shutdown) != nil {
			_ = httpServer.Close()
		}
	}()
	err := httpServer.Serve(listener)
	stop()
	<-finished
	if !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func proxyNetworks(allow []string) ([]*net.IPNet, error) {
	var networks []*net.IPNet
	for _, text := range allow {
		network, err := webui.ParseNetwork(text)
		if err != nil {
			return nil, err
		}
		networks = append(networks, network)
	}
	return networks, nil
}
