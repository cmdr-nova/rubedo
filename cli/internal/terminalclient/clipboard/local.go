// Package clipboard reads local clipboard contents and terminal clipboard replies.
package clipboard

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"

	"albedo/cli/internal/terminalclient/media"

	"albedo/cli/internal/daemon"
)

func execClipboardCommand(ctx context.Context, limit int, name string, args ...string) ([]byte, error) {
	//nolint:gosec // G204: callers only pass fixed platform clipboard helper binaries and arguments.
	cmd := exec.CommandContext(ctx, name, args...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	defer func() { _ = stdout.Close() }()
	if err = cmd.Start(); err != nil {
		return nil, err
	}
	// Killing the command does not close stdout held open by a descendant.
	stopClosingStdout := context.AfterFunc(ctx, func() { _ = stdout.Close() })
	defer stopClosingStdout()

	// The extra byte detects oversized output without buffering the rest.
	limited := io.LimitReader(stdout, int64(limit)+1)
	buf, err := io.ReadAll(limited)
	if err != nil || len(buf) > limit {
		// Once reading stops, a child still writing to the pipe could block Wait.
		_ = cmd.Process.Kill()
	}
	waitErr := cmd.Wait()

	if len(buf) > limit {
		return nil, fmt.Errorf("clipboard output exceeds %d bytes", limit)
	}
	if ctx.Err() != nil {
		return buf, ctx.Err()
	}
	if err != nil {
		return buf, err
	}
	return buf, waitErr
}

func IsRemote() bool {
	return os.Getenv("SSH_CONNECTION") != "" || os.Getenv("SSH_CLIENT") != "" || os.Getenv("MOSH_CONNECTION") != ""
}

func HasImage() bool {
	if IsRemote() {
		return false
	}

	ctx, cancel := context.WithTimeout(context.Background(), 1*time.Second)
	defer cancel()

	switch runtime.GOOS {
	case "darwin":
		if _, err := exec.LookPath("pngpaste"); err == nil {
			if out, err := execClipboardCommand(ctx, media.MaxImageBytes, "pngpaste", "-b"); err == nil && len(out) == 0 {
				return true
			}
		}
		out, err := execClipboardCommand(ctx, media.MaxImageBytes, "osascript", "-e", "clipboard info")
		if err != nil {
			return false
		}
		s := string(out)
		return strings.Contains(s, "«class PNGf»") || strings.Contains(s, "JPEG picture") || strings.Contains(s, "TIFF picture")

	case "linux":
		for _, tool := range linuxClipboards() {
			out, err := execClipboardCommand(ctx, media.MaxImageBytes, tool.name, tool.types...)
			if err == nil && strings.Contains(string(out), "image/") {
				return true
			}
		}
		return false
	}

	return false
}

type linuxClipboard struct {
	read  func(mime string) []string
	name  string
	types []string
}

// wayland first, since a compositor usually sets DISPLAY for xwayland too.
func linuxClipboards() []linuxClipboard {
	tools := []struct {
		linuxClipboard

		env string
	}{
		{linuxClipboard{func(mime string) []string { return []string{"-t", mime} }, "wl-paste", []string{"--list-types"}}, "WAYLAND_DISPLAY"},
		{linuxClipboard{func(mime string) []string {
			return []string{"-selection", "clipboard", "-t", mime, "-o"}
		}, "xclip", []string{"-selection", "clipboard", "-t", "TARGETS", "-o"}}, "DISPLAY"},
	}
	var found []linuxClipboard
	for _, tool := range tools {
		if os.Getenv(tool.env) == "" {
			continue
		}
		if _, err := exec.LookPath(tool.name); err == nil {
			found = append(found, tool.linuxClipboard)
		}
	}
	return found
}

func File(ctx context.Context) string {
	switch runtime.GOOS {
	case "darwin":
		return darwinClipboardFile(ctx)
	case "linux":
		return linuxClipboardFile(ctx)
	}
	return ""
}

func darwinClipboardFile(ctx context.Context) string {
	info, err := execClipboardCommand(ctx, media.MaxImageBytes, "osascript", "-e", "clipboard info")
	if err != nil || !strings.Contains(string(info), "«class furl»") {
		return ""
	}
	out, err := execClipboardCommand(ctx, media.MaxImageBytes, "osascript", "-e", "POSIX path of (the clipboard as «class furl»)")
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func linuxClipboardFile(ctx context.Context) string {
	for _, tool := range linuxClipboards() {
		types, err := execClipboardCommand(ctx, media.MaxImageBytes, tool.name, tool.types...)
		if err != nil || !strings.Contains(string(types), "text/uri-list") {
			continue
		}
		list, err := execClipboardCommand(ctx, media.MaxImageBytes, tool.name, tool.read("text/uri-list")...)
		if err != nil {
			continue
		}
		if path := clipboardFirstFileURI(string(list)); path != "" {
			return path
		}
	}
	return ""
}

func clipboardFirstFileURI(uriList string) string {
	for line := range strings.Lines(uriList) {
		if uri, err := url.Parse(strings.TrimSpace(line)); err == nil && uri.Scheme == "file" {
			return uri.Path
		}
	}
	return ""
}

func parseAppleScriptHex(out []byte) ([]byte, error) {
	s, ok1 := strings.CutPrefix(strings.TrimSpace(string(out)), "«data ")
	s, ok2 := strings.CutSuffix(s, "»")
	if !ok1 || !ok2 {
		return nil, errors.New("not an AppleScript hex payload")
	}
	fields := strings.Fields(s)
	if len(fields) == 0 {
		return nil, errors.New("empty AppleScript data")
	}
	// Skip the 4-char ostype code (e.g. PNGf, JPEG)
	if len(fields[0]) <= 4 {
		return nil, errors.New("missing hex payload in AppleScript data")
	}
	return hex.DecodeString(fields[0][4:])
}

func ReadImage() (*daemon.ImageAttachment, error) {
	if IsRemote() {
		return nil, errors.New("remote clipboard image unsupported")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	var data []byte
	var err error

	switch runtime.GOOS {
	case "darwin":
		if _, errPath := exec.LookPath("pngpaste"); errPath == nil {
			data, err = execClipboardCommand(ctx, media.MaxClipBytes, "pngpaste", "-")
		} else {
			// the clipboard answers with hex, two bytes for each one it holds.
			rawOut, errCmd := execClipboardCommand(ctx, 2*media.MaxClipBytes+64, "osascript", "-e", "get the clipboard as «class PNGf»")
			if errCmd != nil {
				return nil, errCmd
			}
			data, err = parseAppleScriptHex(rawOut)
		}

	case "linux":
		tools := linuxClipboards()
		if len(tools) == 0 {
			return nil, errors.New("no display or clipboard tool available")
		}
		data, err = execClipboardCommand(ctx, media.MaxClipBytes, tools[0].name, tools[0].read("image/png")...)

	default:
		return nil, fmt.Errorf("clipboard images are not supported on %s", runtime.GOOS)
	}

	if err != nil {
		return nil, fmt.Errorf("could not read clipboard image: %w", err)
	}

	return DecodeImage(data)
}

func DecodeImage(data []byte) (*daemon.ImageAttachment, error) {
	if len(data) == 0 {
		return nil, errors.New("clipboard contains no image data")
	}
	img, err := media.AttachPicture(data)
	if err != nil {
		return nil, fmt.Errorf("clipboard image %w", err)
	}
	return img, nil
}
