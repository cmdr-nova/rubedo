package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"syscall"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/qr"
	"albedo/cli/internal/webui"
	"github.com/spf13/cobra"
)

type webOptions struct {
	allow                              []string
	port                               int
	save, local, stop, newLink, noOpen bool
}

func managedWeb(cmd *cobra.Command, deps Dependencies, conn *daemon.Connection, options webOptions, dist string) error {
	settings, err := daemon.GetSettings(cmd.Context(), conn)
	if err != nil {
		return err
	}
	patch := map[string]any{"web_enabled": !options.stop}
	if !options.stop {
		if _, err = os.Stat(filepath.Join(dist, "index.html")); err != nil {
			return fmt.Errorf("the web client is not built; run npm ci && npm run build in web/: %w", err)
		}
		if cmd.Flags().Changed("port") {
			if options.port == 0 {
				listener, listenErr := net.Listen("tcp", "127.0.0.1:0")
				if listenErr != nil {
					return listenErr
				}
				options.port = listener.Addr().(*net.TCPAddr).Port
				_ = listener.Close()
			}
			patch["web_port"] = options.port
			settings.UI.WebPort = options.port
		}
		if cmd.Flags().Changed("local") {
			patch["web_local"] = options.local
			settings.UI.WebLocal = options.local
		}
		if cmd.Flags().Changed("allow") || options.save {
			for _, text := range options.allow {
				if _, parseErr := webui.ParseNetwork(text); parseErr != nil {
					return parseErr
				}
			}
			if options.allow == nil {
				options.allow = []string{}
			}
			patch["web_allow"], settings.UI.WebAllow = options.allow, options.allow
			local := cmd.Flags().Changed("local") && options.local
			patch["web_local"], settings.UI.WebLocal = local, local
		}
		if err = checkWebPort(settings.UI.WebPort); err != nil {
			return err
		}
		_, err = webui.LaunchKey()
		if err != nil {
			return err
		}
	}
	before, _ := webui.ReadStatus()
	if before.DaemonPID != conn.Snapshot().Pid {
		before.Sequence = 0
	}
	if err = daemon.SaveWebSettings(cmd.Context(), conn, settings.UI.ETag, patch); err != nil {
		return err
	}
	previousPID := 0
	if options.newLink {
		if _, err = webui.RotateKey(); err != nil {
			return err
		}
		if manifest, readErr := webui.ReadManifest(webui.ManifestPath()); readErr == nil && manifest.Managed && webui.ManifestAlive(manifest) {
			previousPID = manifest.PID
			child, findErr := os.FindProcess(previousPID)
			if findErr != nil {
				return findErr
			}
			// Restart also closes authenticated WebSocket and SSE connections.
			if signalErr := child.Signal(syscall.SIGTERM); signalErr != nil && !errors.Is(signalErr, os.ErrProcessDone) {
				return signalErr
			}
		}
	}
	ctx, cancel := context.WithTimeout(cmd.Context(), 15*time.Second)
	defer cancel()
	ticker := time.NewTicker(50 * time.Millisecond)
	defer ticker.Stop()
	for {
		manifest, err := webui.ReadManifest(webui.ManifestPath())
		alive := err == nil && webui.ManifestAlive(manifest)
		if options.stop && (!alive || !manifest.Managed) {
			_, err := fmt.Fprintln(cmd.OutOrStdout(), "albedo web is off")
			return err
		}
		configured := manifest.ConfiguredPort == settings.UI.WebPort &&
			manifest.Local == settings.UI.WebLocal && slices.Equal(manifest.Allow, settings.UI.WebAllow)
		if !options.stop && alive && manifest.PID != previousPID && manifest.Managed && configured {
			key, err := webui.LaunchKey()
			if err != nil {
				return err
			}
			bound := strconv.Itoa(manifest.Port)
			link := manifest.URL + "/?key=" + key
			return printWebLinks(cmd, deps, link, bound, manifest.Names, manifest.Addresses, options.noOpen)
		}
		status, statusErr := webui.ReadStatus()
		if !options.stop && statusErr == nil && status.DaemonPID == conn.Snapshot().Pid &&
			status.Sequence > before.Sequence && status.Error != "" &&
			status.Port == settings.UI.WebPort && status.Local == settings.UI.WebLocal &&
			slices.Equal(status.Allow, settings.UI.WebAllow) &&
			(previousPID == 0 || status.ChildPID != previousPID) {
			return fmt.Errorf("the daemon's web client did not start: %s", status.Error)
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("no matching web listener was published on port %d: %w (check %s)", settings.UI.WebPort, ctx.Err(), filepath.Join(filepath.Dir(webui.ManifestPath()), "daemon.log"))
		case <-ticker.C:
		}
	}
}

func checkWebPort(port int) error {
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if err == nil && manifest.Port == port && webui.ManifestAlive(manifest) {
		if manifest.Managed {
			return nil
		}
		return fmt.Errorf("a foreground albedo web (pid %d) already serves port %d; stop it with Ctrl-C in its terminal or kill %d, or choose --port <other-port>", manifest.PID, port, manifest.PID)
	}
	if port == 0 {
		return nil
	}
	listener, err := net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
	if err != nil {
		return fmt.Errorf("web port %d is in use or unavailable; stop the other listener or choose --port <other-port>: %w", port, err)
	}
	return listener.Close()
}

func printWebLinks(cmd *cobra.Command, deps Dependencies, link, bound string, names, addresses []string, noOpen bool) error {
	out := cmd.OutOrStdout()
	if _, err := fmt.Fprintf(out, "albedo web is serving at %s\n", link); err != nil {
		return err
	}
	target, err := url.Parse(link)
	if err != nil {
		return err
	}
	key := target.Query().Get("key")
	launch := func(host string) string { return "http://" + net.JoinHostPort(host, bound) + "/?key=" + key }
	var phone string
	if len(names) > 0 {
		phone = launch(names[0])
		fmt.Fprintf(out, "  on your tailnet: %s\n", phone)
	}
	for _, address := range addresses {
		shared := launch(address)
		fmt.Fprintf(out, "  on the network: %s\n", shared)
		if phone == "" {
			phone = shared
		}
	}
	if phone != "" && deps.Terminal != nil && deps.Terminal.Capable {
		if code, err := qr.Encode(phone); err == nil {
			fmt.Fprintf(out, "\n%s", code.Render())
		}
	}
	if !noOpen && deps.Terminal != nil && deps.Terminal.OpenBrowser != nil {
		deps.Terminal.OpenBrowser(link)
	}
	return nil
}
