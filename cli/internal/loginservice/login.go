// Package loginservice owns native user-service definitions and manager calls.
package loginservice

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
)

type Service struct{ role, path, name, domain, home string }

func For(role, daemonHome string) (Service, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return Service{}, err
	}
	sum := sha256.Sum256([]byte(daemonHome))
	name := fmt.Sprintf("systems.albedo.%s-%x", role, sum[:8])
	switch {
	case UsesLaunchd():
		return Service{role, filepath.Join(home, "Library", "LaunchAgents", name+".plist"), name, "gui/" + strconv.Itoa(os.Getuid()), daemonHome}, nil
	case runtime.GOOS == "linux":
		root := os.Getenv("XDG_CONFIG_HOME")
		if root == "" {
			root = filepath.Join(home, ".config")
		}
		return Service{role, filepath.Join(root, "systemd", "user", name+".service"), name + ".service", "", daemonHome}, nil
	default:
		return Service{}, errors.New("saved services require macOS or Linux")
	}
}

func (s Service) Installed() (bool, error) {
	_, err := os.Stat(s.path)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	return err == nil, err
}

func (s Service) manager(ctx context.Context, args ...string) (string, error) {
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
	output, err := serviceCommand(ctx, name, args...).CombinedOutput()
	if err != nil {
		return string(output), fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, strings.TrimSpace(string(output)))
	}
	return string(output), nil
}

func (s Service) Start(ctx context.Context) error {
	if runtime.GOOS == "darwin" {
		if _, err := s.manager(ctx, "print", s.domain+"/"+s.name); err != nil {
			if exit, ok := errors.AsType[*exec.ExitError](err); !ok || exit.ExitCode() != 113 {
				return err
			}
			_, err = s.manager(ctx, "bootstrap", s.domain, s.path)
			return err
		}
		_, err := s.manager(ctx, "kickstart", s.domain+"/"+s.name)
		return err
	}
	_, err := s.manager(ctx, "start", s.name)
	return err
}

func (s Service) Stop(ctx context.Context) error {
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

func (s Service) Remove(ctx context.Context) error {
	if err := s.Stop(ctx); err != nil {
		return err
	}
	if runtime.GOOS == "linux" {
		if _, err := s.manager(ctx, "disable", s.name); err != nil {
			return err
		}
	}
	if err := os.Remove(s.path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if runtime.GOOS == "linux" {
		_, err := s.manager(ctx, "daemon-reload")
		return err
	}
	return nil
}

// Executable preserves moving package links instead of pinning their targets.
func Executable() (string, error) {
	if path, err := exec.LookPath(os.Args[0]); err == nil {
		switch filepath.Base(path) {
		case "albedo-web", "albedo-acp", "albedo-tui":
			meta := filepath.Join(filepath.Dir(path), "albedo")
			if _, lookupErr := exec.LookPath(meta); lookupErr != nil {
				resolved, resolveErr := filepath.EvalSymlinks(path)
				if resolveErr != nil {
					return "", resolveErr
				}
				meta = filepath.Join(filepath.Dir(resolved), "albedo")
			}
			path, err = exec.LookPath(meta)
			if err != nil {
				return "", err
			}
		}
		return filepath.Abs(path)
	}
	return os.Executable()
}

func xmlText(text string) string {
	var out bytes.Buffer
	_ = xml.EscapeText(&out, []byte(text))
	return out.String()
}

func unitQuote(text string) string {
	return strconv.Quote(strings.ReplaceAll(text, "%", "%%"))
}

func (s Service) Install(ctx context.Context, options ...string) error {
	return s.writeRegistration(ctx, true, nil, options...)
}

func (unit WebUnit) Install(ctx context.Context, options ...string) error {
	return unit.writeRegistration(ctx, true, unit.savedEnvironment, options...)
}

// Refresh writes the next launch definition without starting a stopped service.
func (unit WebUnit) Refresh(ctx context.Context, options ...string) error {
	return unit.writeRegistration(ctx, false, unit.savedEnvironment, options...)
}

func (s Service) writeRegistration(ctx context.Context, start bool, saved map[string]string, options ...string) error {
	if runtime.GOOS == "linux" && strings.ContainsAny(s.home, "\n\r") {
		return errors.New("service home contains a line break")
	}
	executable, err := Executable()
	if err != nil {
		return err
	}
	args := append([]string{executable, s.role, "--foreground", "--service"}, options...)
	environment := []string{"ALBEDO_HOME=" + s.home}
	for _, key := range []string{"PATH", "ALBEDO_ROOT", "ALBEDO_DAEMON", "ALBEDO_WEB_DIST"} {
		value := os.Getenv(key)
		// Store defaults come from the package wrapper at launch. Keep a
		// previously registered override unless the caller supplies a new one.
		storeDefault := (key == "ALBEDO_DAEMON" || key == "ALBEDO_WEB_DIST") && strings.HasPrefix(value, "/nix/store/")
		if value == "" || storeDefault {
			value = saved[key]
		}
		if value != "" {
			environment = append(environment, key+"="+value)
		}
	}
	data := s.renderRegistration(args, environment, false)
	if _, err := publishServiceFile(s.path, data); err != nil {
		return err
	}
	if runtime.GOOS == "linux" {
		if _, err := s.manager(ctx, "daemon-reload"); err != nil {
			return err
		}
		if !start {
			return nil
		}
		_, err := s.manager(ctx, "enable", "--now", s.name)
		return err
	}
	if !start {
		return nil
	}
	return s.Start(ctx)
}

func (s Service) renderRegistration(args, environment []string, legacy bool) []byte {
	logPath := filepath.Join(s.home, s.role+".log")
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
		for _, entry := range environment {
			key, value, _ := strings.Cut(entry, "=")
			fmt.Fprint(&data, "<key>", xmlText(key), "</key><string>", xmlText(value), "</string>")
		}
		data.WriteString("</dict>\n<key>RunAtLoad</key><true/>\n")
		if s.role == "web" && !legacy {
			data.WriteString("<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>\n<key>AbandonProcessGroup</key><true/>\n")
		} else {
			data.WriteString("<key>KeepAlive</key><true/>\n")
		}
		fmt.Fprint(&data, `<key>StandardOutPath</key><string>`, xmlText(logPath), `</string>
<key>StandardErrorPath</key><string>`, xmlText(logPath), `</string>
</dict></plist>
`)
	} else {
		fmt.Fprint(&data, "[Unit]\nDescription=albedo ", s.role, "\n\n[Service]\nType=simple\nExecStart=")
		for _, arg := range args {
			fmt.Fprint(&data, unitQuote(strings.ReplaceAll(arg, "$", "$$")), " ")
		}
		if s.role == "web" && !legacy {
			data.WriteString("\nKillMode=process\nRestart=on-failure\nRestartSec=3\n")
		} else {
			data.WriteString("\nRestart=always\nRestartSec=3\n")
		}
		for _, entry := range environment {
			key, value, _ := strings.Cut(entry, "=")
			fmt.Fprintln(&data, "Environment="+unitQuote(key+"="+value))
		}
		output := strings.ReplaceAll("append:"+logPath, "%", "%%")
		if legacy {
			output = unitQuote("append:" + logPath)
		}
		fmt.Fprint(&data, "StandardOutput=", output, "\nStandardError=", output, "\n\n[Install]\nWantedBy=default.target\n")
	}
	return []byte(data.String())
}

func LingerNote(ctx context.Context) string {
	if runtime.GOOS != "linux" {
		return ""
	}
	output, err := serviceCommand(ctx, "loginctl", "show-user", strconv.Itoa(os.Getuid()), "--property=Linger", "--value").Output()
	if err != nil || strings.TrimSpace(string(output)) != "yes" {
		return "To start the user service at boot and keep it available after you log out, run loginctl enable-linger.\n"
	}
	return ""
}

func serviceCommand(ctx context.Context, name string, args ...string) *exec.Cmd {
	//nolint:gosec // G204: invokes fixed service-manager CLI (or ALBEDO_* test override)
	return exec.CommandContext(ctx, name, args...)
}
