package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
)

func newWeb(deps Dependencies) *cobra.Command {
	var port, replacePort int
	var noOpen, save, local, foreground, serve, stop, newLink, tailnetHTTPS, service bool
	var allow []string
	var publicURL string
	command := &cobra.Command{Use: "web", Short: "serve the browser client", Long: `Serve the browser client and open it. The daemon is found or started as for
the terminal client. Open the printed link in your browser. A loopback-only
listener needs no sign-in. Shared and published listeners require sign-in by
default. Keep sign-in links private. The web server keeps running
after this command exits.
Use --stop to stop it, --new-link to sign browsers out, or --foreground to
serve in this terminal until Ctrl-C.

Use install to run at login, status to inspect the gateway and service, and
uninstall to remove the CLI-installed service.

In a terminal it also draws a QR code of the link another device can reach (the
tailnet name, else the first network address) so a phone can scan it.

On a machine signed in to Tailscale it also serves your tailnet (100.64.0.0/10)
and answers to the machine's tailnet name, printing a link for it; other
devices on the tailnet open that link. --local serves this machine only.

--allow opens it to devices on a network as well, instead of the tailnet: it
listens on this machine's addresses inside that network and prints a link for
each, and only devices on an allowed network may connect. A network is CIDR
(10.0.0.0/8) or an address whose trailing zeros stand for any (10.0.0.0).
A bare 0.0.0.0 or :: is refused; give 0.0.0.0/0 or ::/0 to allow every client.
Repeat --allow for several networks.

Use --save with --allow to save networks and install or update the login service.
Use --save without --allow to clear saved networks and remove the CLI-installed
login service if present.

--bind-url selects the HTTP listener, for example http://127.0.0.1:4317
or http://0.0.0.0:4317. A port in the URL takes precedence over --port.
--no-auth disables browser sign-in. Anyone who can reach the gateway and
passes any configured network filter can control the daemon.

--public-url names the origin a proxy in front serves this through
(https://albedo.example); the printed link and QR code carry it.
--tailnet-https points tailscale serve at this listener instead, which gives
the page an https origin on the machine's MagicDNS name, so notifications and
clipboard work. It needs HTTPS certificates turned on for the tailnet, refuses
a serve config that publishes anything else or uses Funnel, and removes its
handler when the server stops.

The client is read from web/dist in the albedo checkout, or from ALBEDO_WEB_DIST.`, Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		dist := os.Getenv("ALBEDO_WEB_DIST")
		if dist == "" {
			dist = filepath.Join(deps.ProjectRoot, "web", "dist")
		}
		if port < 0 || port > 65535 || replacePort < 0 || replacePort > 65535 {
			return fmt.Errorf("port must be between 0 and 65535")
		}
		options := webui.Options{Port: port, Allow: allow, Local: local, TailnetHTTPS: tailnetHTTPS}
		if publicURL != "" {
			public, err := webui.ParseOrigin(publicURL)
			if err != nil {
				return err
			}
			options.Public = public.String()
		}
		if !foreground && !serve {
			return backgroundWeb(cmd, deps, options, save, stop, newLink, noOpen)
		}
		// Detached and supervised children use the settings supplied by their launcher.
		selection, err := webGatewaySelection(cmd, !serve && !service)
		if err != nil {
			return err
		}
		selection.apply(&options)
		if err = validateWebListener(options); err != nil {
			return err
		}
		lock, lockErr := serverLock("web")
		if lockErr != nil {
			return lockErr
		}
		defer lock.Close()
		conn, err := deps.Application.Connect(cmd.Context())
		if err != nil {
			return err
		}
		settings, err := daemon.GetSettings(cmd.Context(), conn)
		if err != nil {
			return err
		}
		if len(options.Allow) == 0 && !options.Local {
			options.Allow = settings.UI.WebAllow
		}
		access := webui.NewAccess()
		bind, addresses, names, tailnet, err := configureWebAccess(cmd, access, options)
		if err != nil {
			return err
		}
		listener, err := listenWeb(bind, options, replacePort)
		if err != nil {
			return err
		}
		defer listener.Close()
		options.Port = listener.Addr().(*net.TCPAddr).Port
		noAuth := webWithoutAuth(bind, options)
		server, err := webui.New(dist, conn, noAuth)
		if err != nil {
			return err
		}
		server.Access = access
		if options.TailnetHTTPS {
			claim, err := tailnet.ServeHTTPS(options.Port)
			if err != nil {
				return err
			}
			origin, err := claim.Claim(cmd.Context())
			if err != nil {
				return err
			}
			options.Public = origin.String()
			// Tailscale's handler outlives this process unless it is removed:
			// take it down on Ctrl-C, --stop and a failed start alike.
			defer releaseTailnet(cmd, options.Port)
		}
		if public := options.PublicOrigin(); public != nil {
			server.Publish(public)
		}
		host := bind
		if bind == "0.0.0.0" {
			host = "127.0.0.1"
		}
		mode := webui.LaunchForeground
		switch {
		case service:
			mode = webui.LaunchService
		case serve:
			mode = webui.LaunchDetached
		}
		// A proven stop request ends the gateway as SIGTERM would, where the
		// CLI cannot signal it through a PID-bound handle (stopGateway).
		ctx, shutdown := context.WithCancel(cmd.Context())
		defer shutdown()
		server.Identity = &webui.Identity{Secret: webui.NewGatewaySecret(), PID: os.Getpid(), Stop: shutdown}
		manifest := webui.Manifest{
			Options: options, Names: names, Addresses: addresses, PID: os.Getpid(),
			URL: webui.HTTPOrigin(host, options.Port).String(), NoAuth: noAuth, Build: webui.RunningBuild(),
			Listen: bind, Secret: server.Identity.Secret, Mode: mode, WebDist: absolutePath(dist),
		}
		manifestPath := webui.ManifestPath()
		if existing, readErr := webui.ReadManifest(manifestPath); readErr != nil || !webui.ManifestAlive(existing) {
			if err := webui.WriteManifest(manifestPath, manifest); err != nil {
				return fmt.Errorf("cannot write web.json: %w", err)
			}
			defer func() {
				if current, readErr := webui.ReadManifest(manifestPath); readErr == nil && current.PID == os.Getpid() {
					_ = os.Remove(manifestPath)
				}
			}()
		}
		served := make(chan error, 1)
		go func() { served <- serveGateway(ctx, listener, server) }()
		// The links are printed once the gateway serves, since a link
		// carries the key only to an address that proves it reaches it.
		if !serve && !service {
			if err := printWebLinks(cmd, deps, server.Key(), manifest, noOpen); err != nil {
				shutdown()
				<-served
				return err
			}
		}
		return <-served
	}}
	addWebGatewayFlags(command.Flags())
	command.Flags().IntVar(&port, "port", 4317, "port to serve on; 0 picks a free one")
	command.Flags().BoolVar(&noOpen, "no-open", false, "print the link without opening a browser")
	command.Flags().StringArrayVar(&allow, "allow", nil, "serve devices on this network instead of the tailnet (CIDR, or 10.0.0.0 for 10.0.0.0/8); repeatable")
	command.Flags().BoolVar(&local, "local", false, "serve this machine only, even on a tailnet")
	command.MarkFlagsMutuallyExclusive("local", "allow")
	command.Flags().BoolVar(&save, "save", false, "with --allow, save networks and install or update the login service. Without --allow, clear saved networks and remove the CLI-installed service.")
	command.Flags().BoolVar(&service, "service", false, "supervised web server")
	_ = command.Flags().MarkHidden("service")
	command.Flags().BoolVar(&foreground, "foreground", false, "serve in this terminal until interrupted")
	command.Flags().BoolVar(&serve, "serve", false, "background web server")
	_ = command.Flags().MarkHidden("serve")
	command.Flags().IntVar(&replacePort, "replace-port", 0, "port a replacement takes for a bind URL's port 0")
	_ = command.Flags().MarkHidden("replace-port")
	command.Flags().BoolVar(&stop, "stop", false, "stop the background web server")
	command.Flags().BoolVar(&newLink, "new-link", false, "replace the sign-in link and sign browsers out")
	command.Flags().StringVar(&publicURL, "public-url", "", "origin a proxy in front serves this through (https://host), for links and requests")
	command.Flags().BoolVar(&tailnetHTTPS, "tailnet-https", false, "serve https on your tailnet through tailscale serve, printing its https link")
	command.MarkFlagsMutuallyExclusive("public-url", "tailnet-https")
	command.MarkFlagsMutuallyExclusive("local", "tailnet-https")
	command.MarkFlagsMutuallyExclusive("foreground", "serve", "stop")
	command.MarkFlagsMutuallyExclusive("stop", "new-link")
	command.MarkFlagsMutuallyExclusive("foreground", "new-link")
	command.MarkFlagsMutuallyExclusive("save", "foreground", "serve", "stop")
	command.AddCommand(webInstall(deps), webUninstall(), webStatus())
	return command
}

// serveGateway serves handler on listener until ctx ends, then closes every
// connection, streams included.
func serveGateway(ctx context.Context, listener net.Listener, handler http.Handler) error {
	httpServer := &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		<-ctx.Done()
		httpServer.Close()
	}()
	if err := httpServer.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
