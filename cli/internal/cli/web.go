package cli

import (
	"errors"
	"fmt"
	"io"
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
keep that link to yourself. The daemon keeps serving after this command exits.
Use --stop to turn it off, --new-link to sign every browser out, or
--foreground to serve in this terminal until Ctrl-C.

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
the daemon's settings; managed runs always remember them. --save alone forgets them.
Anyone holding a link controls the daemon, so only open it to your own devices.

The client is read from web/dist in the albedo checkout, or from ALBEDO_WEB_DIST.`, Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		dist := os.Getenv("ALBEDO_WEB_DIST")
		if dist == "" {
			dist = filepath.Join(deps.ProjectRoot, "web", "dist")
		}
		if port < 0 || port > 65535 {
			return fmt.Errorf("port must be between 0 and 65535")
		}
		var conn *daemon.Connection
		var err error
		if serve {
			conn, err = deps.Application.Existing(cmd.Context())
		} else {
			conn, err = deps.Application.Connect(cmd.Context())
		}
		if err != nil {
			return err
		}
		if conn == nil {
			return fmt.Errorf("the owning daemon is not running")
		}
		if !foreground && !serve {
			return managedWeb(cmd, deps, conn, webOptions{
				port: port, allow: allow, save: save, local: local,
				stop: stop, newLink: newLink, noOpen: noOpen,
			}, dist)
		}
		server, err := webui.New(dist, conn)
		if err != nil {
			return err
		}
		if err = server.UsePersistentKey(); err != nil {
			return err
		}
		if newLink {
			if _, err = webui.RotateKey(); err != nil {
				return err
			}
			if err = server.UsePersistentKey(); err != nil {
				return err
			}
		}
		settings, err := daemon.GetSettings(cmd.Context(), conn)
		if err != nil {
			return err
		}
		if serve {
			port, local, allow = settings.UI.WebPort, settings.UI.WebLocal, settings.UI.WebAllow
		}
		if save && !serve {
			if err = daemon.SaveWebAllow(cmd.Context(), conn, settings.UI.ETag, allow); err != nil {
				return fmt.Errorf("cannot save the allowed networks: %w", err)
			}
		} else if len(allow) == 0 && !local {
			allow = settings.UI.WebAllow
		}
		var networks []*net.IPNet
		for _, text := range allow {
			if local {
				break
			}
			network, parseErr := webui.ParseNetwork(text)
			if parseErr != nil {
				return parseErr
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
			machine, addressErr := webui.NetworkAddresses()
			if addressErr != nil {
				return fmt.Errorf("cannot list this machine's network addresses: %w", addressErr)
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
			probe, listenErr := net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
			if listenErr != nil {
				return fmt.Errorf("cannot listen on 127.0.0.1:%d, is another albedo web running? (use --port to pick another): %w", port, listenErr)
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
			ownsManifest = serve && !existing.Managed && existing.Port != boundPort
		}
		if ownsManifest {
			manifest := webui.Manifest{
				PID: os.Getpid(), Port: boundPort, URL: "http://127.0.0.1:" + bound,
				Addresses: addresses, Names: names, Managed: serve,
				ConfiguredPort: port, Local: local, Allow: allow,
			}
			if err := webui.WriteManifest(manifestPath, manifest); err != nil {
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
		if serve {
			go func() {
				_, _ = io.Copy(io.Discard, cmd.InOrStdin())
				_ = httpServer.Close()
			}()
		}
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
	command.Flags().BoolVar(&serve, "serve", false, "daemon-owned web child")
	_ = command.Flags().MarkHidden("serve")
	command.Flags().BoolVar(&stop, "stop", false, "turn the daemon's web client off")
	command.Flags().BoolVar(&newLink, "new-link", false, "replace the sign-in link and sign every browser out")
	command.MarkFlagsMutuallyExclusive("foreground", "serve", "stop")
	command.MarkFlagsMutuallyExclusive("stop", "new-link")
	return command
}
