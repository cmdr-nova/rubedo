package cli

import (
	"context"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"time"

	"albedo/cli/internal/config"
	"albedo/cli/internal/loginservice"
	"albedo/cli/internal/qr"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
)

func backgroundWeb(cmd *cobra.Command, deps Dependencies, options webui.Options, save, stop, rotate, noOpen bool) error {
	home := config.HomeDir()
	lock, lockErr := serverLock("web-control")
	if lockErr != nil {
		return lockErr
	}
	defer lock.Close()
	unit, serviceErr := loginservice.FindWebForControl(cmd.Context(), home)
	if serviceErr != nil {
		return serviceErr
	}
	if unit.Declared {
		if save || cmd.Flags().Changed("local") || cmd.Flags().Changed("port") || cmd.Flags().Changed("allow") || cmd.Flags().Changed("public-url") || cmd.Flags().Changed("tailnet-https") {
			return fmt.Errorf("%s is externally managed; change its declaration", unit.Name())
		}
		return declaredWeb(cmd, deps, unit, stop, rotate, noOpen)
	}
	if save || unit.Registered() {
		return managedWeb(cmd, deps, unit, options, save, stop, rotate, noOpen)
	}
	manifest, manifestErr := webui.ReadManifest(webui.ManifestPath())
	alive := manifestErr == nil && webui.ManifestAlive(manifest)
	running := manifest.Options
	if alive && !stop {
		if cmd.Flags().Changed("port") && options.Port != running.Port ||
			cmd.Flags().Changed("local") && options.Local != running.Local ||
			cmd.Flags().Changed("public-url") && options.Public != running.Public ||
			cmd.Flags().Changed("tailnet-https") && options.TailnetHTTPS != running.TailnetHTTPS ||
			cmd.Flags().Changed("allow") && !options.SameAllow(running) {
			return fmt.Errorf("albedo web is already serving with different options; run albedo web --stop first")
		}
	}
	if alive && (stop || rotate) {
		if err := stopDetached(manifest.PID); err != nil {
			return err
		}
		alive = false
	}
	if rotate && manifestErr == nil {
		// Restart how the last server was published, even if it died without
		// removing web.json: its tailscale handler still points at the port.
		options = manifest.Options
	}
	if stop {
		// A server that died without cleaning up left its handler behind.
		if manifest.TailnetHTTPS {
			releaseTailnet(cmd, manifest.Port)
		}
		_, err := fmt.Fprintln(cmd.OutOrStdout(), "albedo web is off")
		return err
	}
	if !alive {
		if rotate {
			if err := os.Remove(webui.KeyPath()); err != nil && !os.IsNotExist(err) {
				return err
			}
		}
		args := serveArgs(options)
		if err := startDetached(cmd.Context(), args, filepath.Join(home, "web.log"), func(pid int) bool {
			manifest, _ = webui.ReadManifest(webui.ManifestPath())
			return manifest.PID == pid && webui.ManifestAlive(manifest)
		}); err != nil {
			return err
		}
	}
	key, err := os.ReadFile(webui.KeyPath())
	if err != nil {
		return err
	}
	return printWebLinks(cmd, deps, string(key), manifest, noOpen)
}

// serveArgs is the command line that starts this server in the background, so
// the child reaches the same networks and prints the same origin. A recorded
// origin that no longer parses is left out, rather than handed to the child to
// reject.
func serveArgs(options webui.Options) []string {
	args := []string{"--serve", "--no-open", "--port", strconv.Itoa(options.Port)}
	for _, network := range options.Allow {
		args = append(args, "--allow", network)
	}
	if options.Local {
		args = append(args, "--local")
	}
	switch public := options.PublicOrigin(); {
	case options.TailnetHTTPS:
		args = append(args, "--tailnet-https")
	case public != nil:
		args = append(args, "--public-url", public.String())
	}
	return args
}

// webGrace is how long a background server may take to start or stop: a claim
// on tailscale serve runs up to five tailscale commands.
const webGrace = 30 * time.Second

// releaseTailnet removes the tailscale serve handler for the listener on port,
// even after Ctrl-C, and says so when it cannot.
func releaseTailnet(cmd *cobra.Command, port int) {
	if err := webui.NewServe(port).Release(context.WithoutCancel(cmd.Context())); err != nil {
		fmt.Fprintf(cmd.ErrOrStderr(), "could not remove the tailscale serve handler: %v\n", err)
	}
}

// printWebLinks prints the link that signs this machine in, the links other
// devices reach the server by, and a QR code of the first of those.
func printWebLinks(cmd *cobra.Command, deps Dependencies, key string, manifest webui.Manifest, noOpen bool) error {
	out := cmd.OutOrStdout()
	direct := func(host string) string {
		return webui.LaunchLink(&url.URL{Scheme: "http", Host: net.JoinHostPort(host, strconv.Itoa(manifest.Port))}, key)
	}
	link := direct("127.0.0.1")
	var reachable []string
	public := manifest.PublicOrigin()
	if public != nil {
		link = webui.LaunchLink(public, key)
		reachable = append(reachable, link)
	}
	if _, err := fmt.Fprintf(out, "albedo web is serving at %s\n", link); err != nil {
		return err
	}
	// A public origin on the tailnet's own name is this machine over https; its
	// direct http links would only lose the secure origin (notifications,
	// clipboard).
	tailnetPublic := public != nil && slices.Contains(manifest.Names, public.Hostname())
	if len(manifest.Names) > 0 && !tailnetPublic {
		onTailnet := direct(manifest.Names[0])
		fmt.Fprintf(out, "  on your tailnet: %s\n", onTailnet)
		reachable = append(reachable, onTailnet)
	}
	for _, address := range manifest.Addresses {
		if tailnetPublic && webui.TailscaleNetwork.Contains(net.ParseIP(address)) {
			continue
		}
		shared := direct(address)
		fmt.Fprintf(out, "  on the network: %s\n", shared)
		reachable = append(reachable, shared)
	}
	// Only a link another device can reach is worth scanning.
	if len(reachable) > 0 && deps.Terminal != nil && deps.Terminal.Capable {
		if code, err := qr.Encode(reachable[0]); err == nil {
			fmt.Fprintf(out, "\n%s", code.Render())
		}
	}
	if !noOpen && deps.Terminal != nil && deps.Terminal.OpenBrowser != nil {
		deps.Terminal.OpenBrowser(link)
	}
	return nil
}
