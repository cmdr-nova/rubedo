package terminalclient

import (
	"strings"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/terminalclient/chrome"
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

func (c *Client) footerKey(x int) (tea.KeyPressMsg, bool) {
	for _, span := range c.footerSpans {
		if x >= span.Start && x < span.End {
			return shortcutKey(span.Key, x-span.Start)
		}
	}
	return tea.KeyPressMsg{}, false
}

func shortcutKey(label string, column int) (tea.KeyPressMsg, bool) {
	name := strings.ToLower((chrome.Hint{Key: label}).InputAt(column))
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
