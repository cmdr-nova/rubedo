package agents

import (
	"strings"

	"albedo/cli/internal/terminalclient/chrome"

	"charm.land/lipgloss/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/rivo/uniseg"
)

// Graph coordinates are absolute. The backing buffer contains just the
// visible interval, even when the selected descendant is far below the root.
type agentCanvas struct {
	buffer *uv.Buffer
	styles map[chrome.RGB]uv.Shared[uv.Style]
	top    int
}

func newCanvas(width, height, top int) *agentCanvas {
	return &agentCanvas{buffer: uv.NewBuffer(width, height), styles: make(map[chrome.RGB]uv.Shared[uv.Style]), top: top}
}

func (c *agentCanvas) visible(y int) bool {
	return y >= c.top && y < c.top+c.buffer.Height()
}

func (c *agentCanvas) put(x, y int, text string, hue chrome.RGB) {
	if !c.visible(y) {
		return
	}
	style, ok := c.styles[hue]
	if !ok {
		style = uv.Share(uv.Style{Fg: lipgloss.Color(hue.Hex())})
		c.styles[hue] = style
	}
	width := c.buffer.Width()
	line := c.buffer.Line(y - c.top)
	g := uniseg.NewGraphemes(text)
	for x < width && g.Next() {
		cluster := g.Str()
		n := ansi.StringWidth(cluster)
		if n == 0 {
			continue
		}
		if x >= 0 && x+n <= width {
			line.Set(x, &uv.Cell{Width: n, Content: cluster, Style: style})
		}
		x += n
	}
}

func (c *agentCanvas) line(y int) string {
	row := c.buffer.Line(y).Render()
	return row + strings.Repeat(" ", max(0, c.buffer.Width()-ansi.StringWidth(row)))
}

type nodeTarget struct {
	id        string
	x, y, end int
}

func (c *agentCanvas) recordNodeTarget(m *Model, id, name string, x, y int) {
	if c.visible(y) {
		m.nodeTargets = append(m.nodeTargets, nodeTarget{id: id, x: x + 1, y: y - c.top + 1, end: min(c.buffer.Width()+1, x+3+ansi.StringWidth(name))})
	}
}
