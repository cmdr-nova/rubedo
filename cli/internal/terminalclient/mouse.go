package terminalclient

import (
	"albedo/cli/internal/terminalui"
	"image"
	"strings"

	"albedo/cli/internal/tui/chrome"
	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

func (c *Client) keys(render chrome.FooterRenderer) string {
	if c.workspace.PointerModal() {
		return render(c.width, c.workspace.DialogHints(), "", false)
	}
	return c.screens[c.workspace.Route()].Keys(c.width, render)
}

func (c *Client) shortcuts() []chrome.Hint {
	var actions []chrome.Hint
	c.keys(func(_ int, hints []chrome.Hint, _ string, _ bool) string {
		actions = hints
		return ""
	})
	return chrome.ShortcutHints(actions)
}

// Read only the leading sequence of advertised shortcuts on the footer row.
// The remaining cells belong to status text and cannot dispatch an action.
func (c *Client) footerKey(x int) (tea.KeyPressMsg, bool) {
	content := c.contentView().Content
	_, line, ok := strings.Cut(content, "\n")
	if !ok {
		return tea.KeyPressMsg{}, false
	}
	if i := strings.LastIndexByte(line, '\n'); i >= 0 {
		line = line[i+1:]
	}
	line = ansi.Strip(line)
	trimmed := strings.TrimLeft(line, " ")
	x -= len(line) - len(trimmed)
	hints := c.shortcuts()
	for x >= 0 && len(trimmed) > 0 {
		matched := false
		for _, hint := range hints {
			label := ansi.Strip(chrome.KeyHints(hint))
			rest, ok := strings.CutPrefix(trimmed, label)
			if !ok || label == "" {
				continue
			}
			w := ansi.StringWidth(label)
			if x < w {
				return shortcutKey(hint.Key, x)
			}
			trimmed, matched = strings.CutPrefix(rest, " · ")
			if !matched {
				return tea.KeyPressMsg{}, false
			}
			x -= w + 3
			break
		}
		if !matched {
			break
		}
	}
	return tea.KeyPressMsg{}, false
}

func shortcutKey(label string, column int) (tea.KeyPressMsg, bool) {
	name := strings.ToLower(label)
	if name == "tab/↑↓" && column < 3 {
		name = "tab"
	}
	for _, pair := range []struct {
		label, left, right string
		split              int
	}{
		{"↑↓", "up", "down", 1}, {"←→", "left", "right", 1}, {"shift+↑↓", "shift+up", "shift+down", 7}, {"alt+↑↓", "alt+up", "alt+down", 5},
		{"tab/↑↓", "up", "down", 5}, {"tab/shift+tab", "tab", "shift+tab", 4}, {"pgup/pgdn", "pgup", "pgdown", 5},
		{"ctrl+n/p", "ctrl+n", "ctrl+p", 7}, {"ctrl+p/n", "ctrl+p", "ctrl+n", 7}, {"ctrl+home/end", "ctrl+home", "ctrl+end", 10},
	} {
		if name == pair.label {
			name = pair.right
			if column < pair.split {
				name = pair.left
			}
			break
		}
	}
	var key tea.KeyPressMsg
	for {
		mod, rest, ok := strings.Cut(name, "+")
		if !ok {
			break
		}
		switch mod {
		case "ctrl":
			key.Mod |= tea.ModCtrl
		case "shift":
			key.Mod |= tea.ModShift
		case "alt":
			key.Mod |= tea.ModAlt
		default:
			return key, false
		}
		name = rest
	}
	if code, ok := map[string]rune{"enter": tea.KeyEnter, "esc": tea.KeyEscape, "tab": tea.KeyTab, "f1": tea.KeyF1, "space": tea.KeySpace, "backspace": tea.KeyBackspace, "up": tea.KeyUp, "down": tea.KeyDown, "left": tea.KeyLeft, "←": tea.KeyLeft, "right": tea.KeyRight, "→": tea.KeyRight, "pgup": tea.KeyPgUp, "pgdown": tea.KeyPgDown, "home": tea.KeyHome, "end": tea.KeyEnd}[name]; ok {
		key.Code = code
		if name == "space" {
			key.Text = " "
		}
		return key, true
	}
	rs := []rune(name)
	if len(rs) != 1 {
		return key, false
	}
	key.Code = rs[0]
	if key.Mod == 0 {
		key.Text = name
	}
	return key, true
}

// Resolve the click using the same layout and current selection as the screen.
// Up and Down retain screen-specific effects, such as loading a folder preview.
func (c *Client) pickRow(x, y int) *terminalui.RowPick {
	screen := c.screens[c.workspace.Route()]
	if screen.Page == nil {
		return nil
	}
	page := screen.Page()
	if page.Pick == nil {
		return nil
	}
	page.Pick.Point = image.Pt(x, y)
	page.Render(c.width, c.height, c.theme())
	if !page.Pick.Found {
		return nil
	}
	return page.Pick
}
