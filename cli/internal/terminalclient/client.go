// Package terminalclient owns the Bubble Tea event loop, screen routing and
// terminal frame. Each mounted screen keeps its own input and request state.
package terminalclient

import (
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/chrome"
	"github.com/charmbracelet/x/ansi"
	"image"
	"strings"
	"time"

	"bloomfx.dev/bloom/anim"
	tea "charm.land/bubbletea/v2"
)

type Route int

const (
	Chat Route = iota
	Sessions
	Models
	Extensions
	Tree
	Context
	Page
	Accounts
	Capabilities
	Webhooks
	Discord
	Config
	Agents
	Folders
	Quota
	Usage
	Settings
	RouteCount
)

// Screen binds a model's three terminal operations to the same route.
type Screen struct {
	Keys   func(int, chrome.FooterRenderer) string
	Page   func() terminalui.Page
	Draw   func() string
	Input  func(tea.Msg) tea.Cmd
	Resize func(int, int)
}

func BindPage[T any, P interface {
	*T
	Update(tea.Msg) (T, tea.Cmd)
	Page() terminalui.Page
	Keys(int, chrome.FooterRenderer) string
	SetSize(int, int)
}](p P) Screen {
	return Screen{Keys: p.Keys, Page: p.Page, Resize: p.SetSize, Input: func(msg tea.Msg) tea.Cmd {
		next, cmd := p.Update(msg)
		*p = next
		return cmd
	}}
}

type Workspace interface {
	Start() tea.Cmd
	Route() Route
	Receive(tea.Msg) (bool, tea.Cmd)
	Size(int, int)
	WindowTitle() string
	Overlay(string) string
	PointerModal() bool
	DialogHints() []chrome.Hint
	DialogShortcut(x, y int) (string, int)
	Attached() *Client
}

type Client struct {
	painted       *tea.View
	theme         func() terminalui.Chrome
	workspace     Workspace
	screens       [RouteCount]Screen
	entrance      anim.Presence
	width, height int
	side, top     int
	detailBounds  image.Rectangle
	detailOffset  int
	detailRoute   Route
	keysOffset    int
	keysOpen      bool
	focused       bool
}

func New(workspace Workspace, screens [RouteCount]Screen, theme func() terminalui.Chrome) *Client {
	return &Client{workspace: workspace, screens: screens, theme: theme, focused: true}
}

func (c *Client) Init() tea.Cmd { return c.workspace.Start() }

func (c *Client) visible() *Client {
	for c.workspace.Attached() != nil {
		c = c.workspace.Attached()
	}
	return c
}

// Dispatch also serves attached daemons. Only the outermost client schedules
// presentation frames, so a forwarded message cannot start a second animation.
func (c *Client) Dispatch(msg tea.Msg) tea.Cmd {
	c.painted = nil
	if wheel, ok := msg.(tea.MouseWheelMsg); ok {
		switch c.visible().workspace.Route() {
		case Chat, Sessions, Agents, Folders: // These screens use the pointer position.
		default:
			switch wheel.Button {
			case tea.MouseWheelUp:
				msg = tea.KeyPressMsg{Code: tea.KeyUp}
			case tea.MouseWheelDown:
				msg = tea.KeyPressMsg{Code: tea.KeyDown}
			}
		}
	}
	if handled, cmd := c.workspace.Receive(msg); handled {
		return cmd
	}
	if size, ok := msg.(tea.WindowSizeMsg); ok {
		c.width, c.height = size.Width, size.Height
		c.workspace.Size(size.Width, size.Height)
		for _, s := range c.screens {
			s.Resize(size.Width, size.Height)
		}
		return nil
	}
	return c.screens[c.workspace.Route()].Input(msg)
}

func (c *Client) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch event := msg.(type) {
	case tea.WindowSizeMsg:
		c.side, c.top = 0, 0
		if event.Width >= 40 {
			c.side = 2
		}
		if event.Height >= 16 {
			c.top = 1
		}
		event.Width -= 2 * c.side
		event.Height -= 2 * c.top
		msg = event
	case tea.MouseMsg:
		mouse := event.Mouse()
		mouse.X -= c.side
		mouse.Y -= c.top
		switch event.(type) {
		case tea.MouseClickMsg:
			host := c.visible()
			if mouse.X < 0 || mouse.Y < 0 || mouse.X >= host.width || mouse.Y >= host.height {
				return c, nil
			}
			msg = tea.MouseClickMsg(mouse)
		case tea.MouseReleaseMsg:
			msg = tea.MouseReleaseMsg(mouse)
		case tea.MouseMotionMsg:
			msg = tea.MouseMotionMsg(mouse)
		case tea.MouseWheelMsg:
			msg = tea.MouseWheelMsg(mouse)
		}
	case anim.FrameMsg:
		return c, c.entrance.Update(msg)
	case tea.FocusMsg:
		c.focused = true
	case tea.BlurMsg:
		c.focused = false
		c.entrance = anim.Presence{}
	}
	if key, ok := msg.(tea.KeyPressMsg); ok && key.Code == tea.KeyF1 {
		c.keysOpen = !c.keysOpen
		c.keysOffset = 0
		return c, nil
	}
	if c.keysOpen {
		switch v := msg.(type) {
		case tea.KeyPressMsg:
			switch v.String() {
			case "esc":
				c.keysOpen = false
			case "up":
				c.keysOffset--
			case "down":
				c.keysOffset++
			case "pgup":
				c.keysOffset -= max(1, c.visible().height-3)
			case "pgdown":
				c.keysOffset += max(1, c.visible().height-3)
			}
			return c, nil
		case tea.MouseClickMsg:
			if v.Button == tea.MouseLeft {
				host := c.visible()
				hints := host.shortcuts()
				index, col, close := chrome.ShortcutAt(len(hints), c.keysOffset, host.width, host.height, v.X, v.Y)
				if close {
					c.keysOpen = false
				}
				if index >= 0 {
					if key, ok := shortcutKey(hints[index].Key, col); ok {
						c.keysOpen = false
						if key.Code != tea.KeyF1 {
							return c.Update(key)
						}
					}
				}
			}
			return c, nil
		case tea.MouseWheelMsg:
			switch v.Button {
			case tea.MouseWheelUp:
				c.keysOffset -= 3
			case tea.MouseWheelDown:
				c.keysOffset += 3
			}
			return c, nil
		case tea.MouseMsg, tea.PasteMsg, tea.KeyReleaseMsg:
			return c, nil
		}
	}
	host := c.visible()
	if wheel, ok := msg.(tea.MouseWheelMsg); ok && !host.workspace.PointerModal() && host.detailRoute == host.workspace.Route() && image.Pt(wheel.X, wheel.Y).In(host.detailBounds) {
		switch wheel.Button {
		case tea.MouseWheelUp:
			host.detailOffset = max(0, host.detailOffset-3)
		case tea.MouseWheelDown:
			host.detailOffset += 3
		}
		c.painted = nil
		return c, nil
	}
	switch msg.(type) {
	case tea.MouseClickMsg, tea.MouseWheelMsg, tea.KeyPressMsg, tea.WindowSizeMsg:
		host.detailOffset = 0
	}
	if click, ok := msg.(tea.MouseClickMsg); ok && click.Button == tea.MouseLeft {
		if host.workspace.PointerModal() {
			label, col := host.workspace.DialogShortcut(click.X, click.Y)
			if key, ok := shortcutKey(label, col); ok {
				return c.Update(key)
			}
			return c, nil
		}
		if click.Y != host.height-1 {
			if pick := host.pickRow(click.X, click.Y); pick != nil {
				if pick.Action != "" {
					for _, hint := range host.shortcuts() {
						if hint.Key == pick.Action && hint.Does == pick.Description {
							if key, ok := shortcutKey(hint.Key, 0); ok {
								return c.Update(key)
							}
						}
					}
				}
				steps := pick.Steps
				key := tea.KeyDown
				if steps < 0 {
					steps, key = -steps, tea.KeyUp
				}
				var cmds []tea.Cmd
				for range steps {
					cmds = append(cmds, host.Dispatch(tea.KeyPressMsg{Code: key}))
				}
				return c, tea.Batch(cmds...)
			}
		}
		if click.Y == host.height-1 {
			if key, ok := host.footerKey(click.X); ok {
				return c.Update(key)
			}
		}
	}
	before := c.visible()
	route := before.workspace.Route()
	cmd := c.Dispatch(msg)
	after := c.visible()
	if c.focused && (before != after || route != after.workspace.Route()) && after.workspace.Route() != Chat {
		c.entrance = anim.NewPresence(anim.Duration(180*time.Millisecond), anim.FPS(24))
		cmd = tea.Batch(cmd, c.entrance.Show())
	}
	return c, cmd
}

func (c *Client) View() tea.View {
	view := c.contentView()
	if c.keysOpen {
		host := c.visible()
		help := host.keys(chrome.KeyList)
		lines := strings.Split(help, "\n")
		view.SetContent(host.theme().Shortcuts(view.Content, lines, &c.keysOffset, host.width, host.height))
		view.Cursor = nil
	}
	if c.side != 0 {
		pad := strings.Repeat(" ", c.side)
		view.SetContent(pad + strings.ReplaceAll(view.Content, "\n", "\n"+pad))
	}
	if c.top != 0 {
		view.SetContent("\n" + view.Content + "\n")
	}
	if view.Cursor != nil {
		cursor := *view.Cursor
		cursor.X += c.side
		cursor.Y += c.top
		view.Cursor = &cursor
	}
	return view
}

func (c *Client) contentView() tea.View {
	host := c.visible()
	route := host.workspace.Route()
	animated := c.focused && route != Chat && c.entrance.Animating()
	if c.painted == nil || !animated {
		screen := host.screens[route]
		var body string
		host.detailBounds = image.Rectangle{}
		if host.detailRoute != route {
			host.detailOffset = 0
		}
		host.detailRoute = route
		if screen.Page != nil {
			page := screen.Page()
			page.DetailBounds = &host.detailBounds
			if detail := page.Detail; detail != nil && host.detailOffset > 0 {
				page.Detail = func(w, h int) []string {
					rows := detail(w, h+host.detailOffset)
					end := len(rows)
					for end > 0 && strings.TrimSpace(ansi.Strip(rows[end-1])) == "" {
						end--
					}
					host.detailOffset = min(host.detailOffset, max(0, end-h))
					return rows[host.detailOffset:min(len(rows), host.detailOffset+h)]
				}
			}
			body = page.Render(host.width, host.height, host.theme())
		} else {
			body = screen.Draw()
		}
		view := tea.NewView(host.workspace.Overlay(body))
		view.WindowTitle = host.workspace.WindowTitle()
		view.ReportFocus = true
		view.AltScreen = true
		view.MouseMode = tea.MouseModeCellMotion
		if !animated {
			return view
		}
		c.painted = &view
	}
	view := *c.painted
	header, body, ok := strings.Cut(view.Content, "\n")
	if ok {
		progress := c.entrance.Progress()
		glyph := "·"
		if progress >= 0.45 {
			glyph = "✧"
		}
		header = strings.Replace(header, "✦", glyph, 1)
		// Pulse the existing rule without shifting the title or the filter below.
		offset := 0
		for range int(progress * 12) {
			i := strings.Index(header[offset:], "─")
			if i < 0 {
				break
			}
			offset += i + len("─")
		}
		header = header[:offset] + strings.Replace(header[offset:], "─", "━", 1)
		view.SetContent(header + "\n" + body)
	}
	return view
}
