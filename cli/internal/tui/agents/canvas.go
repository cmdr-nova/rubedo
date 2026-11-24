package agents

import (
	"strings"

	"albedo/cli/internal/tui/chrome"

	"charm.land/lipgloss/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/rivo/uniseg"
)

// Graph coordinates are absolute. The backing buffer contains just the
// visible interval, even when the selected descendant is far below the root.
type agentCanvas struct {
	buffer *uv.Buffer
	styles map[chrome.RGB]*uv.Style
	top    int
}

func newCanvas(width, height, top int) *agentCanvas {
	return &agentCanvas{buffer: uv.NewBuffer(width, height), styles: make(map[chrome.RGB]*uv.Style), top: top}
}

func (c *agentCanvas) visible(y int) bool {
	return y >= c.top && y < c.top+c.buffer.Height()
}

func (c *agentCanvas) put(x, y int, text string, hue chrome.RGB) {
	if !c.visible(y) {
		return
	}
	style := c.styles[hue]
	if style == nil {
		style = &uv.Style{Fg: lipgloss.Color(hue.Hex())}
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
