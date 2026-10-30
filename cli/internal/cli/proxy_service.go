package cli

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/xml"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/proxyserver"
	"albedo/cli/internal/webui"
	"github.com/spf13/cobra"
)

type proxyService struct{ path, name, domain string }

func userProxyService() (proxyService, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return proxyService{}, err
	}
	sum := sha256.Sum256([]byte(config.HomeDir()))
	name := fmt.Sprintf("systems.albedo.proxy-%x", sum[:8])
	switch runtime.GOOS {
	case "darwin":
		return proxyService{filepath.Join(home, "Library", "LaunchAgents", name+".plist"), name, "gui/" + strconv.Itoa(os.Getuid())}, nil
	case "linux":
		root := os.Getenv("XDG_CONFIG_HOME")
		if root == "" {
			root = filepath.Join(home, ".config")
		}
		return proxyService{filepath.Join(root, "systemd", "user", name+".service"), name + ".service", ""}, nil
	default:
		return proxyService{}, errors.New("saved proxy services require macOS or Linux")
	}
}

func (s proxyService) installed() (bool, error) {
	_, err := os.Stat(s.path)
	if os.IsNotExist(err) {
		return false, nil
	}
	return err == nil, err
}

func (s proxyService) manager(ctx context.Context, args ...string) (string, error) {
	name, override := "systemctl", "ALBEDO_SYSTEMCTL"
	if runtime.GOOS == "darwin" {
		name, override = "launchctl", "ALBEDO_LAUNCHCTL"
	} else {
		args = append([]string{"--user"}, args...)
	}
	if value := os.Getenv(override); value != "" {
		name = value
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, name, args...).CombinedOutput()
	if err != nil {
		return string(output), fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, strings.TrimSpace(string(output)))
	}
	return string(output), nil
}

func (s proxyService) start(ctx context.Context) error {
	if runtime.GOOS == "darwin" {
		if _, err := s.manager(ctx, "print", s.domain+"/"+s.name); err != nil {
			_, err = s.manager(ctx, "bootstrap", s.domain, s.path)
			return err
		}
		_, err := s.manager(ctx, "kickstart", s.domain+"/"+s.name)
		return err
	}
	_, err := s.manager(ctx, "start", s.name)
	return err
}

func (s proxyService) stop(ctx context.Context) error {
	if runtime.GOOS == "darwin" {
		if _, err := s.manager(ctx, "print", s.domain+"/"+s.name); err != nil {
			var exit *exec.ExitError
			if errors.As(err, &exit) && exit.ExitCode() == 113 {
				return nil
			}
			return err
		}
		_, err := s.manager(ctx, "bootout", s.domain+"/"+s.name)
		return err
	}
	_, err := s.manager(ctx, "stop", s.name)
	return err
}

func (s proxyService) remove(ctx context.Context) error {
	if err := s.stop(ctx); err != nil {
		return err
	}
	if runtime.GOOS == "linux" {
		if _, err := s.manager(ctx, "disable", s.name); err != nil {
			return err
		}
	}
	if err := os.Remove(s.path); err != nil && !os.IsNotExist(err) {
		return err
	}
	if runtime.GOOS == "linux" {
		_, err := s.manager(ctx, "daemon-reload")
		return err
	}
	return nil
}

// proxyExecutable preserves moving package links instead of pinning their targets.
func proxyExecutable() (string, error) {
	path, err := exec.LookPath(os.Args[0])
	if err != nil {
		return "", err
	}
	return filepath.Abs(path)
}

func xmlText(text string) string {
	var out bytes.Buffer
	_ = xml.EscapeText(&out, []byte(text))
	return out.String()
}

func unitQuote(text string) string {
	return strconv.Quote(strings.ReplaceAll(text, "%", "%%"))
}

func (s proxyService) install(ctx context.Context, port int, quiet bool) error {
	executable, err := proxyExecutable()
	if err != nil {
		return err
	}
	args := []string{executable, "proxy", "--foreground", "--service", "--port", strconv.Itoa(port)}
	if quiet {
		args = append(args, "--quiet")
	}
	environment := map[string]string{"ALBEDO_HOME": config.HomeDir()}
	for _, key := range []string{"PATH", "ALBEDO_ROOT", "ALBEDO_DAEMON"} {
		if value := os.Getenv(key); value != "" {
			environment[key] = value
		}
	}
	logPath := filepath.Join(config.HomeDir(), "proxy.log")
	var data strings.Builder
	if runtime.GOOS == "darwin" {
		fmt.Fprint(&data, `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>`, xmlText(s.name), `</string>
<key>ProgramArguments</key><array>`)
		for _, arg := range args {
			fmt.Fprint(&data, "<string>", xmlText(arg), "</string>")
		}
		data.WriteString("</array><key>EnvironmentVariables</key><dict>")
		for key, value := range environment {
			fmt.Fprint(&data, "<key>", xmlText(key), "</key><string>", xmlText(value), "</string>")
		}
		fmt.Fprint(&data, `</dict>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>StandardOutPath</key><string>`, xmlText(logPath), `</string>
<key>StandardErrorPath</key><string>`, xmlText(logPath), `</string>
</dict></plist>
`)
	} else {
		data.WriteString("[Unit]\nDescription=albedo proxy\n\n[Service]\nType=simple\nExecStart=")
		for _, arg := range args {
			fmt.Fprint(&data, unitQuote(strings.ReplaceAll(arg, "$", "$$")), " ")
		}
		data.WriteString("\nRestart=always\nRestartSec=3\n")
		for key, value := range environment {
			fmt.Fprintln(&data, "Environment="+unitQuote(key+"="+value))
		}
		fmt.Fprint(&data, "StandardOutput=", unitQuote("append:"+logPath), "\nStandardError=", unitQuote("append:"+logPath), "\n\n[Install]\nWantedBy=default.target\n")
	}
	if err := os.MkdirAll(filepath.Dir(s.path), 0o700); err != nil {
		return err
	}
	if err := os.WriteFile(s.path, []byte(data.String()), 0o600); err != nil {
		return err
	}
	if runtime.GOOS == "linux" {
		if _, err := s.manager(ctx, "daemon-reload"); err != nil {
			return err
		}
		_, err := s.manager(ctx, "enable", "--now", s.name)
		return err
	}
	return s.start(ctx)
}

func proxyLingerNote(ctx context.Context) string {
	if runtime.GOOS != "linux" {
		return ""
	}
	output, err := exec.CommandContext(ctx, "loginctl", "show-user", strconv.Itoa(os.Getuid()), "--property=Linger", "--value").Output()
	if err != nil || strings.TrimSpace(string(output)) != "yes" {
		return "to keep it running after logout and start it at boot, run: loginctl enable-linger\n"
	}
	return ""
}

func managedProxy(cmd *cobra.Command, deps Dependencies, service proxyService, options webui.Options, quiet, rotate, stop, save, installed bool) error {
	ctx, out := cmd.Context(), cmd.OutOrStdout()
	if stop {
		if err := service.stop(ctx); err != nil {
			return err
		}
		fmt.Fprintln(out, "stopped albedo proxy. it will return at the next login; forget it with: albedo proxy --save")
		return nil
	}
	manifest, readErr := readProxyManifest()
	alive := readErr == nil && webui.ManifestAlive(manifest.Manifest)
	if installed && !save {
		if cmd.Flags().Changed("allow") || cmd.Flags().Changed("port") || cmd.Flags().Changed("quiet") || cmd.Flags().Changed("public-url") || cmd.Flags().Changed("tailnet-https") {
			return errors.New("albedo proxy has a login service; use --save to change its networks or port, or albedo proxy --save to forget it")
		}
	}
	if save && (options.Public != "" || options.TailnetHTTPS) {
		return errors.New("the proxy login service does not save --public-url or --tailnet-https")
	}
	prepared, err := deps.Application.PrepareProxy(ctx)
	if err != nil {
		return err
	}
	forgetting := save && len(options.Allow) == 0
	if !prepared.Enabled && !forgetting {
		fmt.Fprintln(out, "the proxy extension is off. turn it on in /extensions, then run albedo proxy again.")
		return nil
	}
	if save {
		settings, settingsErr := daemon.GetSettings(ctx, prepared.Connection)
		if settingsErr != nil {
			return settingsErr
		}
		if err = daemon.SaveProxyAllow(ctx, prepared.Connection, settings.UI.ETag, options.Allow); err != nil {
			return fmt.Errorf("cannot save the allowed networks: %w", err)
		}
		if installed {
			if err := service.remove(ctx); err != nil {
				return err
			}
		} else if alive {
			if err := stopDetached(manifest.PID); err != nil {
				return err
			}
		}
		if forgetting {
			fmt.Fprintln(out, "forgot the proxy networks and removed its login service.")
			return nil
		}
	}
	key, err := proxyserver.LoadKey(rotate)
	if err != nil {
		return err
	}
	if save {
		if err = service.install(ctx, options.Port, quiet); err != nil {
			return err
		}
	} else if err = service.start(ctx); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, webGrace)
	defer cancel()
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	for {
		manifest, err = readProxyManifest()
		if err == nil && webui.ManifestAlive(manifest.Manifest) {
			break
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("proxy login service did not start (check %s): %w", filepath.Join(config.HomeDir(), "proxy.log"), ctx.Err())
		case <-ticker.C:
		}
	}
	fmt.Fprintln(out, "albedo proxy is running through its login service.")
	fmt.Fprint(out, proxyLingerNote(ctx))
	fmt.Fprint(out, "stop it with: albedo proxy --stop\n\n")
	manifest.Providers, manifest.Unavailable = prepared.Providers, prepared.Unavailable
	printProxySummary(out, key, manifest)
	return nil
}
