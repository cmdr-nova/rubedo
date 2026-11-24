package terminalui

import (
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// Dialog centers a modal in terminal cells. Strip the background's controls
// before dimming it so hidden links and inline images cannot cover the modal.
func Dialog(screen string, rows []string, width, height int, dim lipgloss.Style) string {
	if width < 1 || height < 1 {
		return screen
	}
	base := lipgloss.NewLayer(dim.Width(width).Height(height).MaxWidth(width).MaxHeight(height).Render(ansi.Strip(screen)))
	box := lipgloss.NewLayer(lipgloss.NewStyle().MaxWidth(width).Render(strings.Join(rows[:min(height, len(rows))], "\n")))
	box.X(max(0, (width-box.Width())/2)).Y(max(0, (height-box.Height())/2))
	return lipgloss.NewCompositor(base, box).Render()
}
