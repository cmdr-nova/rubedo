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
	"syscall"
	"time"

	"albedo/cli/internal/config"
)

type loginService struct{ role, path, name, domain string }

func userLoginService(role string) (loginService, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return loginService{}, err
	}
	sum := sha256.Sum256([]byte(config.HomeDir()))
	name := fmt.Sprintf("systems.albedo.%s-%x", role, sum[:8])
	switch runtime.GOOS {
	case "darwin":
		return loginService{role, filepath.Join(home, "Library", "LaunchAgents", name+".plist"), name, "gui/" + strconv.Itoa(os.Getuid())}, nil
	case "linux":
		root := os.Getenv("XDG_CONFIG_HOME")
		if root == "" {
			root = filepath.Join(home, ".config")
		}
		return loginService{role, filepath.Join(root, "systemd", "user", name+".service"), name + ".service", ""}, nil
	default:
		return loginService{}, errors.New("saved services require macOS or Linux")
	}
}

func (s loginService) installed() (bool, error) {
	_, err := os.Stat(s.path)
	if os.IsNotExist(err) {
		return false, nil
	}
	return err == nil, err
}

func (s loginService) manager(ctx context.Context, args ...string) (string, error) {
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

func (s loginService) start(ctx context.Context) error {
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

func (s loginService) stop(ctx context.Context) error {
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

func (s loginService) remove(ctx context.Context) error {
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

// serviceExecutable preserves moving package links instead of pinning their targets.
func serviceExecutable() (string, error) {
	if path, err := exec.LookPath(os.Args[0]); err == nil {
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

func (s loginService) install(ctx context.Context, options ...string) error {
	executable, err := serviceExecutable()
	if err != nil {
		return err
	}
	args := append([]string{executable, s.role, "--foreground", "--service"}, options...)
	environment := map[string]string{"ALBEDO_HOME": config.HomeDir()}
	for _, key := range []string{"PATH", "ALBEDO_ROOT", "ALBEDO_DAEMON", "ALBEDO_WEB_DIST"} {
		if value := os.Getenv(key); value != "" {
			// Package wrappers supply their current store defaults at each start.
			if (key == "ALBEDO_DAEMON" || key == "ALBEDO_WEB_DIST") && strings.HasPrefix(value, "/nix/store/") {
				continue
			}
			environment[key] = value
		}
	}
	logPath := filepath.Join(config.HomeDir(), s.role+".log")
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
		fmt.Fprint(&data, "[Unit]\nDescription=albedo ", s.role, "\n\n[Service]\nType=simple\nExecStart=")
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

func serviceLingerNote(ctx context.Context) string {
	if runtime.GOOS != "linux" {
		return ""
	}
	output, err := exec.CommandContext(ctx, "loginctl", "show-user", strconv.Itoa(os.Getuid()), "--property=Linger", "--value").Output()
	if err != nil || strings.TrimSpace(string(output)) != "yes" {
		return "to keep it running after logout and start it at boot, run: loginctl enable-linger\n"
	}
	return ""
}

// serverLock holds a per-home listener lock until the foreground server exits.
func serverLock(role string) (*os.File, error) {
	if err := os.MkdirAll(config.HomeDir(), 0o700); err != nil {
		return nil, err
	}
	lock, err := os.OpenFile(filepath.Join(config.HomeDir(), role+".lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		lock.Close()
		return nil, fmt.Errorf("albedo %s is already running", role)
	}
	return lock, nil
}
