// Package tuishots renders screen fixtures and checks that they fit the terminal.
package tuishots

import (
	"maps"
	"os"
	"slices"
	"strings"
	"testing"
	"testing/synctest"

	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

// UseTerminal makes the styles what a catppuccin terminal that reported its
// colors gets, as a user's terminal does, instead of the palette-slot
// fallback tests otherwise see (reverse video selection, no tints). It
// restores them after the test, and does nothing without ALBEDO_SHOT_DIR.
func UseTerminal(t *testing.T) {
	t.Helper()
	if os.Getenv("ALBEDO_SHOT_DIR") == "" {
		return
	}
	styles, ramp := chrome.DefaultStyles, chrome.CurrentInk
	t.Cleanup(func() { chrome.DefaultStyles, chrome.CurrentInk = styles, ramp })
	chrome.UseInk(TestInk(t))
}

// TestInk is what a catppuccin terminal that reported its colors gives: mocha,
// or latte when ALBEDO_SHOT_THEME is light, which test/manual/tui_shot.py
// reads too so the picture has the same background.
func TestInk(t *testing.T) chrome.Ink {
	t.Helper()
	theme := mocha
	if os.Getenv("ALBEDO_SHOT_THEME") == "light" {
		theme = latte
	}
	palette := map[int]chrome.RGB{}
	for slot, hex := range theme.palette {
		palette[slot] = *chrome.ParseHex(hex)
	}
	colors := chrome.TermColors{Fg: chrome.ParseHex(theme.fg), Bg: chrome.ParseHex(theme.bg), Palette: palette}
	mixed, ok := chrome.MixInk(colors)
	if !ok {
		t.Fatal("the mock terminal colors were not trusted")
	}
	return mixed
}

// shotTheme is the colors a terminal reports.
type shotTheme struct {
	fg, bg  string
	palette map[int]string
}

var (
	mocha = shotTheme{"#cdd6f4", "#1e1e2e", map[int]string{chrome.AnsiRed: "#f38ba8", chrome.AnsiGreen: "#a6e3a1", chrome.AnsiBlue: "#89b4fa", chrome.AnsiMagenta: "#cba6f7", chrome.AnsiCyan: "#94e2d5"}}
	latte = shotTheme{"#4c4f69", "#eff1f5", map[int]string{chrome.AnsiRed: "#d20f39", chrome.AnsiGreen: "#40a02b", chrome.AnsiBlue: "#1e66f5", chrome.AnsiMagenta: "#8839ef", chrome.AnsiCyan: "#179299"}}
)

func write(t *testing.T, name, view string) {
	t.Helper()
	dir := os.Getenv("ALBEDO_SHOT_DIR")
	if dir == "" {
		return
	}
	if err := os.MkdirAll(dir, 0o750); err != nil { //nolint:gosec // G703: test helper writes screenshots to ALBEDO_SHOT_DIR
		t.Fatal(err)
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = root.Close() }()
	if err := root.WriteFile(name+".ans", []byte(view), 0o600); err != nil {
		t.Fatal(err)
	}
}

// A shot size is a terminal to draw every state in.
type shotSize struct {
	name          string
	width, height int
}

// wide and narrow are the two layouts; 100x24 and 80x24 sit either side of
// paneMinWidth, where the pane moves from beside the list to under it.
var shotSizes = []shotSize{{"wide", 120, 30}, {"100x24", 100, 24}, {"80x24", 80, 24}, {"narrow", 70, 20}}

// State draws one screen fixture at the requested terminal size.
type State struct {
	View func(width, height int) string
	Name string
}

var screens = map[string][]State{}

// Register lists the states a screen can be in, from an init in the
// screen's shot_<screen>_test.go, so the gallery draws all of them in every
// size. Cover what a person would want to look at: the list, a filter typed,
// each confirmation, loading, empty, failure, a notice, a form open.
func Register(screen string, states ...State) {
	screens[screen] = append(screens[screen], states...)
}

// RenderGallery draws every registered state at every size to
// $ALBEDO_SHOT_DIR/<screen>--<state>--<size>.ans. Run one screen with
// -run TestShotGallery/<screen>.
func RenderGallery(t *testing.T) {
	t.Helper()
	if os.Getenv("ALBEDO_SHOT_DIR") == "" {
		t.Skip("set ALBEDO_SHOT_DIR to render the manual gallery")
	}
	UseTerminal(t)
	for _, screen := range slices.Sorted(maps.Keys(screens)) {
		t.Run(screen, func(t *testing.T) {
			render := func(t *testing.T) {
				t.Helper()
				for _, state := range screens[screen] {
					for _, size := range shotSizes {
						view := state.View(size.width, size.height)
						if view == "" {
							t.Errorf("%s/%s drew nothing at %s", screen, state.Name, size.name)
						}
						write(t, screen+"--"+state.Name+"--"+size.name, view)
					}
				}
			}
			withShotClock(t, screen, render)
		})
	}
}

// These screens show elapsed or remaining time. Freeze their clock for both
// the gallery and fit checks so their fixtures show the same state every run.
func withShotClock(t *testing.T, screen string, draw func(*testing.T)) {
	t.Helper()
	if screen == "accounts" || screen == "advanced" {
		synctest.Test(t, draw)
		return
	}
	draw(t)
}

func checkStateFits(t *testing.T, state State, size shotSize) {
	t.Helper()
	view := state.View(size.width, size.height)
	if view == "" {
		t.Errorf("drew nothing at %s", size.name)
		return
	}
	rows := strings.Split(view, "\n")
	if len(rows) > size.height {
		t.Errorf("at %s draws %d rows in %d", size.name, len(rows), size.height)
	}
	for index, row := range rows {
		if width := ansi.StringWidth(row); width > size.width {
			t.Errorf("at %s: row %d is %d cells wide in %d: %q", size.name, index, width, size.width, ansi.Strip(row))
			return
		}
	}
}

// CheckFits draws every registered state at every
// shot size and checks what a terminal can show: something drawn, no more rows
// than the terminal has, and no row wider than it. A row past the width wraps
// and pushes the frame down; a frame taller than the terminal scrolls its top
// away. The gallery itself stays a manual review tool.
func CheckFits(t *testing.T) {
	t.Helper()
	for _, screen := range slices.Sorted(maps.Keys(screens)) {
		for _, state := range screens[screen] {
			// The folder states settle their picker with real waits for
			// ticks, so they draw side by side. Other states may swap
			// package settings while they draw, so they take turns.
			t.Run(screen+"/"+state.Name, func(t *testing.T) {
				if screen == "folders" {
					t.Parallel()
				}
				withShotClock(t, screen, func(t *testing.T) {
					t.Helper()
					for _, size := range shotSizes {
						checkStateFits(t, state, size)
					}
				})
			})
		}
	}
}
