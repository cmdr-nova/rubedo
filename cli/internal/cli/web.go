package cli

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/webui"
	"github.com/spf13/cobra"
)

func newWeb(deps Dependencies) *cobra.Command {
	var port int
	var noOpen, save, local, foreground, serve, stop, newLink bool
	var allow []string
	command := &cobra.Command{Use: "web", Short: "open the canvas client in a browser", Long: `Serve the browser client and open it. The daemon is found or started as for
the terminal client. The page reaches the daemon through this command, which
keeps the daemon's token; it signs the browser in with the link it prints, so
keep that link to yourself. It keeps serving after this command exits.
Use --stop to stop it, --new-link to sign browsers out, or --foreground to
serve in this terminal until Ctrl-C.

In a terminal it also draws a QR code of the link another device can reach (the
tailnet name, else the first network address) so a phone can scan it.

On a machine signed in to Tailscale it also serves your tailnet (100.64.0.0/10)
and answers to the machine's tailnet name, printing a link for it; other
devices on the tailnet open that link. --local serves this machine only.

--allow opens it to devices on a network as well, instead of the tailnet: it
listens on this machine's addresses inside that network and prints a link for
each, and only devices on an allowed network may connect. A network is CIDR
(10.0.0.0/8) or an address whose trailing zeros stand for any (10.0.0.0).
Repeat it for several. --save remembers the networks given, in
the daemon's settings, for every later albedo web; --save alone forgets them.
Anyone holding a link controls the daemon, so only open it to your own devices.

The client is read from web/dist in the albedo checkout, or from ALBEDO_WEB_DIST.`, Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		dist := os.Getenv("ALBEDO_WEB_DIST")
		if dist == "" {
			dist = filepath.Join(deps.ProjectRoot, "web", "dist")
		}
		if port < 0 || port > 65535 {
			return fmt.Errorf("port must be between 0 and 65535")
		}
		if !foreground && !serve {
			return backgroundWeb(cmd, deps, port, allow, local, save, stop, newLink, noOpen)
		}
		conn, err := deps.Application.Connect(cmd.Context())
		if err != nil {
			return err
		}
		server, err := webui.New(dist, conn)
		if err != nil {
			return err
		}
		settings, err := daemon.GetSettings(cmd.Context(), conn)
		if err != nil {
			return err
		}
		if save {
			if err := daemon.SaveWebAllow(cmd.Context(), conn, settings.UI.ETag, allow); err != nil {
				return fmt.Errorf("cannot save the allowed networks: %w", err)
			}
		} else if len(allow) == 0 && !local {
			allow = settings.UI.WebAllow
		}
		var networks []*net.IPNet
		for _, text := range allow {
			network, err := webui.ParseNetwork(text)
			if err != nil {
				return err
			}
			networks = append(networks, network)
		}
		var tailnet webui.Tailnet
		onTailnet := false
		if !local {
			tailnet, onTailnet = webui.CurrentTailnet(cmd.Context())
		}
		implicit := len(networks) == 0 && onTailnet
		if implicit {
			networks = []*net.IPNet{webui.TailscaleNetwork}
		}
		bind := "127.0.0.1"
		var addresses, names []string
		if len(networks) > 0 {
			machine, err := webui.NetworkAddresses()
			if err != nil {
				return fmt.Errorf("cannot list this machine's network addresses: %w", err)
			}
			addresses = server.Share(networks, machine)
			if len(addresses) == 0 && !implicit {
				return fmt.Errorf("this machine has no address in %s", strings.Join(allow, ", "))
			}
			if len(addresses) > 0 {
				bind = "0.0.0.0"
			}
			if onTailnet && slices.ContainsFunc(addresses, func(a string) bool { return webui.TailscaleNetwork.Contains(net.ParseIP(a)) }) {
				server.Answer(tailnet.Names...)
				names = tailnet.Names
			}
		}
		// A wildcard listener binds beside one already on loopback (Go sets
		// SO_REUSEADDR), and the loopback one keeps answering 127.0.0.1, so
		// an older albedo web would silently shadow this one: claim loopback
		// first to find out.
		if bind != "127.0.0.1" && port != 0 {
			probe, err := net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
			if err != nil {
				return fmt.Errorf("cannot listen on 127.0.0.1:%d, is another albedo web running? (use --port to pick another): %w", port, err)
			}
			probe.Close()
		}
		listener, err := net.Listen("tcp", net.JoinHostPort(bind, strconv.Itoa(port)))
		if err != nil {
			return fmt.Errorf("cannot listen on %s:%d (use --port to pick another): %w", bind, port, err)
		}
		boundPort := listener.Addr().(*net.TCPAddr).Port
		bound := strconv.Itoa(boundPort)
		link := server.LaunchURL(net.JoinHostPort("127.0.0.1", bound))
		manifestPath := webui.ManifestPath()
		ownsManifest := true
		if existing, readErr := webui.ReadManifest(manifestPath); readErr == nil && webui.ManifestAlive(existing) {
			ownsManifest = false
		}
		if ownsManifest {
			if err := webui.WriteManifest(manifestPath, webui.Manifest{PID: os.Getpid(), Port: boundPort, URL: "http://127.0.0.1:" + bound, Names: names, Addresses: addresses, Allow: allow, Local: local}); err != nil {
				listener.Close()
				return fmt.Errorf("cannot write web.json: %w", err)
			}
			defer func() {
				if current, readErr := webui.ReadManifest(manifestPath); readErr == nil && current.PID == os.Getpid() {
					_ = os.Remove(manifestPath)
				}
			}()
		}
		if !serve {
			if err := printWebLinks(cmd, deps, link, bound, names, addresses, noOpen); err != nil {
				listener.Close()
				return err
			}
		}
		httpServer := &http.Server{Handler: server, ReadHeaderTimeout: 10 * time.Second}
		go func() {
			<-cmd.Context().Done()
			httpServer.Close()
		}()
		if err := httpServer.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
			return err
		}
		return nil
	}}
	command.Flags().IntVar(&port, "port", 4317, "port to serve on; 0 picks a free one")
	command.Flags().BoolVar(&noOpen, "no-open", false, "print the link without opening a browser")
	command.Flags().StringArrayVar(&allow, "allow", nil, "serve devices on this network instead of the tailnet (CIDR, or 10.0.0.0 for 10.0.0.0/8); repeatable")
	command.Flags().BoolVar(&local, "local", false, "serve this machine only, even on a tailnet")
	command.MarkFlagsMutuallyExclusive("local", "allow")
	command.Flags().BoolVar(&save, "save", false, "remember the --allow networks for later runs (alone, forget them)")
	command.Flags().BoolVar(&foreground, "foreground", false, "serve in this terminal until interrupted")
	command.Flags().BoolVar(&serve, "serve", false, "background web server")
	_ = command.Flags().MarkHidden("serve")
	command.Flags().BoolVar(&stop, "stop", false, "stop the background web server")
	command.Flags().BoolVar(&newLink, "new-link", false, "replace the sign-in link and sign browsers out")
	command.MarkFlagsMutuallyExclusive("foreground", "serve", "stop")
	command.MarkFlagsMutuallyExclusive("stop", "new-link")
	command.MarkFlagsMutuallyExclusive("foreground", "new-link")
	return command
}
