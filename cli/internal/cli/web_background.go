package cli

import (
	"context"
	"fmt"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/qr"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
)

func backgroundWeb(cmd *cobra.Command, deps Dependencies, options webui.Options, save, stop, rotate, noOpen bool) error {
	home := config.HomeDir()
	if err := os.MkdirAll(home, 0o700); err != nil {
		return err
	}
	manifest, manifestErr := webui.ReadManifest(webui.ManifestPath())
	alive := manifestErr == nil && webui.ManifestAlive(manifest)
	running := manifest.Options
	if alive && !stop {
		if cmd.Flags().Changed("port") && options.Port != running.Port ||
			cmd.Flags().Changed("local") && options.Local != running.Local ||
			cmd.Flags().Changed("public-url") && options.Public != running.Public ||
			cmd.Flags().Changed("tailnet-https") && options.TailnetHTTPS != running.TailnetHTTPS ||
			(cmd.Flags().Changed("allow") || save) && !options.SameAllow(running) {
			return fmt.Errorf("albedo web is already serving with different options; run albedo web --stop first")
		}
	}
	if alive && (stop || rotate) {
		if err := syscall.Kill(manifest.PID, syscall.SIGTERM); err != nil {
			return err
		}
		until := time.Now().Add(2 * time.Second)
		for syscall.Kill(manifest.PID, 0) == nil {
			if time.Now().After(until) {
				return fmt.Errorf("web server %d did not stop", manifest.PID)
			}
			time.Sleep(25 * time.Millisecond)
		}
		alive = false
	}
	if rotate && manifestErr == nil {
		// Restart how the last server was published, even if it died without
		// removing web.json: its tailscale handler still points at the port.
		options = manifest.Options
	}
	if stop {
		if manifest.TailnetHTTPS {
			if err := webui.NewServe(manifest.Port).Release(cmd.Context()); err != nil {
				fmt.Fprintf(cmd.ErrOrStderr(), "left the tailnet serve config alone: %v\n", err)
			}
		}
		_, err := fmt.Fprintln(cmd.OutOrStdout(), "albedo web is off")
		return err
	}
	if alive && save {
		conn, err := deps.Application.Connect(cmd.Context())
		if err != nil {
			return err
		}
		settings, err := daemon.GetSettings(cmd.Context(), conn)
		if err != nil {
			return err
		}
		if err := daemon.SaveWebAllow(cmd.Context(), conn, settings.UI.ETag, options.Allow); err != nil {
			return err
		}
	}
	if !alive {
		if rotate {
			if err := os.Remove(webui.KeyPath()); err != nil && !os.IsNotExist(err) {
				return err
			}
		}
		executable, err := os.Executable()
		if err != nil {
			return err
		}
		args := serveArgs(options)
		if save {
			args = append(args, "--save")
		}
		logPath := filepath.Join(home, "web.log")
		log, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
		if err != nil {
			return err
		}
		defer log.Close()
		child := exec.Command(executable, args...)
		child.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
		child.Stdout, child.Stderr = log, log
		if err := child.Start(); err != nil {
			return err
		}
		done := make(chan error, 1)
		go func() { done <- child.Wait() }()
		ctx, cancel := context.WithTimeout(cmd.Context(), 15*time.Second)
		defer cancel()
		ticker := time.NewTicker(25 * time.Millisecond)
		defer ticker.Stop()
		for {
			manifest, _ = webui.ReadManifest(webui.ManifestPath())
			if manifest.PID == child.Process.Pid && webui.ManifestAlive(manifest) {
				break
			}
			select {
			case err := <-done:
				output, _ := os.ReadFile(logPath)
				return fmt.Errorf("web server did not start: %s (%v)", strings.TrimSpace(string(output)), err)
			case <-ctx.Done():
				_ = child.Process.Kill()
				<-done
				return fmt.Errorf("web server startup: %w (check %s)", ctx.Err(), logPath)
			case <-ticker.C:
			}
		}
	}
	key, err := os.ReadFile(webui.KeyPath())
	if err != nil {
		return err
	}
	return printWebLinks(cmd, deps, string(key), strconv.Itoa(manifest.Port), manifest.Names, manifest.Addresses, manifest.PublicOrigin(), noOpen)
}

func printWebLinks(cmd *cobra.Command, deps Dependencies, key, bound string, names, addresses []string, public *url.URL, noOpen bool) error {
	out := cmd.OutOrStdout()
	launch := func(host string) string {
		return webui.LaunchLink(&url.URL{Scheme: "http", Host: net.JoinHostPort(host, bound)}, key)
	}
	link := launch("127.0.0.1")
	if public != nil {
		// A proxy in front answers under its own origin, so the link a device
		// off this machine needs is that one, not loopback's http.
		link = webui.LaunchLink(public, key)
	}
	if _, err := fmt.Fprintf(out, "albedo web is serving at %s\n", link); err != nil {
		return err
	}
	// When the public origin is the tailnet itself, the direct http://name:port
	// link is the same machine over an insecure origin: it loses notifications
	// and clipboard, and the secure link is already printed above. A custom
	// proxy keeps the direct link, which is still useful.
	tailnetPublic := false
	if public != nil {
		for _, name := range names {
			if strings.EqualFold(public.Hostname(), name) {
				tailnetPublic = true
				break
			}
		}
	}
	phone := ""
	if public != nil {
		phone = link
	}
	if len(names) > 0 && !tailnetPublic {
		onTailnet := launch(names[0])
		if onTailnet != link {
			fmt.Fprintf(out, "  on your tailnet: %s\n", onTailnet)
		}
		if phone == "" {
			phone = onTailnet
		}
	}
	for _, address := range addresses {
		if tailnetPublic && webui.TailscaleNetwork.Contains(net.ParseIP(address)) {
			continue
		}
		shared := launch(address)
		if shared != link {
			fmt.Fprintf(out, "  on the network: %s\n", shared)
		}
		if phone == "" {
			phone = shared
		}
	}
	// Only a link another device can reach is worth scanning.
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
