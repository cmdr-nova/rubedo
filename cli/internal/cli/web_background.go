package cli

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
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

func backgroundWeb(cmd *cobra.Command, deps Dependencies, port int, allow []string, local, save, stop, rotate, noOpen bool) error {
	home := config.HomeDir()
	if err := os.MkdirAll(home, 0o700); err != nil {
		return err
	}
	manifest, _ := webui.ReadManifest(webui.ManifestPath())
	alive := webui.ManifestAlive(manifest)
	if alive && !stop {
		if cmd.Flags().Changed("port") && port != manifest.Port ||
			cmd.Flags().Changed("local") && local != manifest.Local ||
			(cmd.Flags().Changed("allow") || save) && !slices.Equal(allow, manifest.Allow) {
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
		if rotate {
			port, allow, local = manifest.Port, manifest.Allow, manifest.Local
		}
		alive = false
	}
	if stop {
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
		if err := daemon.SaveWebAllow(cmd.Context(), conn, settings.UI.ETag, allow); err != nil {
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
		args := []string{"web", "--serve", "--no-open", "--port", strconv.Itoa(port)}
		for _, network := range allow {
			args = append(args, "--allow", network)
		}
		if local {
			args = append(args, "--local")
		}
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
	return printWebLinks(cmd, deps, manifest.URL+"/?key="+string(key), strconv.Itoa(manifest.Port), manifest.Names, manifest.Addresses, noOpen)
}

func printWebLinks(cmd *cobra.Command, deps Dependencies, link, bound string, names, addresses []string, noOpen bool) error {
	out := cmd.OutOrStdout()
	if _, err := fmt.Fprintf(out, "albedo web is serving at %s\n", link); err != nil {
		return err
	}
	key := strings.SplitN(link, "?key=", 2)[1]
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
