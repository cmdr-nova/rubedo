// Screenshots: a test that wants to look at a screen calls shot with what
// the view drew. Without ALBEDO_SHOT_DIR it does nothing, so the gate never
// writes files; test/manual/tui_shot.py turns the .ans files into PNGs.
package tui

import (
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
)

// shotTerminal makes the styles what a catppuccin terminal that reported its
// colors gets, as a user's terminal does, instead of the palette-slot
// fallback tests otherwise see (reverse video selection, no tints). It
// restores them after the test, and does nothing without ALBEDO_SHOT_DIR.
func shotTerminal(t *testing.T) {
	t.Helper()
	if os.Getenv("ALBEDO_SHOT_DIR") == "" {
		return
	}
	styles, ramp := DefaultStyles, transcriptInk
	t.Cleanup(func() { DefaultStyles, transcriptInk = styles, ramp })
	useInk(testInk(t))
}

// testInk is what a catppuccin terminal that reported its colors gives.
func testInk(t *testing.T) ink {
	t.Helper()
	palette := map[int]rgb{}
	for slot, hex := range map[int]string{ansiRed: "#f38ba8", ansiGreen: "#a6e3a1", ansiBlue: "#89b4fa", ansiMagenta: "#cba6f7", ansiCyan: "#94e2d5"} {
		palette[slot] = *parseHex(hex)
	}
	colors := termColors{fg: parseHex("#cdd6f4"), bg: parseHex("#1e1e2e"), palette: palette}
	mixed, ok := mixInk(colors)
	if !ok {
		t.Fatal("the mock terminal colors were not trusted")
	}
	return mixed
}

func shot(t *testing.T, name, view string) {
	t.Helper()
	dir := os.Getenv("ALBEDO_SHOT_DIR")
	if dir == "" {
		return
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, name+".ans"), []byte(view), 0o644); err != nil {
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

// A shot state is one situation of a screen: how it draws in a terminal of
// the given size.
type shotState struct {
	name string
	view func(width, height int) string
}

var shotScreens = map[string][]shotState{}

// registerShots lists the states a screen can be in, from an init in the
// screen's shot_<screen>_test.go, so the gallery draws all of them in every
// size. Cover what a person would want to look at: the list, a filter typed,
// each confirmation, loading, empty, failure, a notice, a form open.
func registerShots(screen string, states ...shotState) {
	shotScreens[screen] = append(shotScreens[screen], states...)
}

// TestShotGallery draws every registered state at every size to
// $ALBEDO_SHOT_DIR/<screen>--<state>--<size>.ans. Run one screen with
// -run TestShotGallery/<screen>.
func TestShotGallery(t *testing.T) {
	if os.Getenv("ALBEDO_SHOT_DIR") == "" {
		t.Skip("set ALBEDO_SHOT_DIR to render the manual gallery")
	}
	shotTerminal(t)
	for _, screen := range slices.Sorted(maps.Keys(shotScreens)) {
		t.Run(screen, func(t *testing.T) {
			for _, state := range shotScreens[screen] {
				for _, size := range shotSizes {
					view := state.view(size.width, size.height)
					if view == "" {
						t.Errorf("%s/%s drew nothing at %s", screen, state.name, size.name)
					}
					shot(t, screen+"--"+state.name+"--"+size.name, view)
				}
			}
		})
	}
}

// TestEveryShotStateFitsItsTerminal draws every registered state at every
// shot size and checks what a terminal can show: something drawn, no more rows
// than the terminal has, and no row wider than it. A row past the width wraps
// and pushes the frame down; a frame taller than the terminal scrolls its top
// away. The gallery itself stays a manual review tool.
func TestEveryShotStateFitsItsTerminal(t *testing.T) {
	for _, screen := range slices.Sorted(maps.Keys(shotScreens)) {
		for _, state := range shotScreens[screen] {
			// The folder states settle their picker with real waits for
			// ticks, so they draw side by side. Other states may swap
			// package settings while they draw, so they take turns.
			t.Run(screen+"/"+state.name, func(t *testing.T) {
				if screen == "folders" {
					t.Parallel()
				}
				for _, size := range shotSizes {
					view := state.view(size.width, size.height)
					if view == "" {
						t.Errorf("drew nothing at %s", size.name)
						continue
					}
					rows := strings.Split(view, "\n")
					if len(rows) > size.height {
						t.Errorf("at %s draws %d rows in %d", size.name, len(rows), size.height)
					}
					for index, row := range rows {
						if width := ansi.StringWidth(row); width > size.width {
							t.Errorf("at %s: row %d is %d cells wide in %d: %q", size.name, index, width, size.width, ansi.Strip(row))
							break
						}
					}
				}
			})
		}
	}
}
