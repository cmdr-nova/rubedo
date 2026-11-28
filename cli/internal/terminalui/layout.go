// Package terminalui lays out the terminal client's screens.
package terminalui

import (
	"charm.land/lipgloss/v2"
	"cmp"
	"image"
	"strings"

	"bloomfx.dev/bloom/flex"
	"github.com/charmbracelet/x/ansi"
)

type Rows func(width, height int) []string

// RowPick maps a pointer cell to navigation within the visible list. Renderers
// record only selectable rows, after headers, clipping and overflow markers.
type RowPick struct {
	Action, Description string
	Bounds              image.Rectangle
	Point               image.Point
	Offset              int
	Steps               int
	Found               bool
}

func (p *RowPick) Row(y, index, cursor int) {
	if p != nil && p.Point.In(p.Bounds) && p.Point.Y == p.Bounds.Min.Y+y+p.Offset {
		p.Steps, p.Found = index-cursor, index >= 0
	}
}

type Page struct {
	Pick                                   *RowPick
	List, Detail                           Rows
	FilterBounds, ListBounds, DetailBounds *image.Rectangle
	DetailWidth                            func(int) int
	Title, Meta, Filter, Footer, Summary   string
	Notices                                []string
}

type Chrome struct {
	Title   func(int, string, string) string
	Rule    lipgloss.Style
	Divider string
}

const SideWidth = 96
const SideHeight = 14

func (p Page) Render(width, height int, chrome Chrome) string {
	width, height = max(1, cmp.Or(width, 80)), max(1, cmp.Or(height, 24))
	// Leave the header and action keys visible even at compact heights.
	header := []string{chrome.Title(width, p.Title, p.Meta)}
	if height >= 12 {
		header = append(header, "")
	}
	filterTop := len(header)
	if p.FilterBounds != nil {
		*p.FilterBounds = image.Rectangle{}
	}
	if p.Filter != "" && height > len(header)+1 {
		for line := range strings.SplitSeq(p.Filter, "\n") {
			if height <= len(header)+1 {
				break
			}
			header = append(header, line)
		}
		if p.FilterBounds != nil {
			*p.FilterBounds = image.Rect(0, filterTop, width, len(header))
		}
		if height >= 9 && height > len(header)+1 {
			header = append(header, "")
		}
	}
	footer := strings.Split(p.Footer, "\n")
	if height >= 12 {
		footer = append([]string{""}, footer...)
	}
	// Keep the latest notices and reserve at least one row for the selection.
	limit := max(0, height-len(header)-len(footer)-1)
	var notices []string
	for _, message := range p.Notices[max(0, len(p.Notices)-limit):] {
		notices = append(notices, strings.Split(ansi.Wrap(message, width, ""), "\n")...)
	}
	header = append(header, notices[max(0, len(notices)-limit):]...)
	body := max(0, height-len(header)-len(footer))
	side := p.Detail != nil && width >= SideWidth && height >= SideHeight
	stack := p.Detail != nil && !side && body >= 12
	if !side && !stack && p.Summary != "" && height >= 16 && body > 1 {
		footer = append([]string{" " + p.Summary}, footer...)
		body--
	}
	if p.DetailBounds != nil {
		*p.DetailBounds = image.Rectangle{}
	}
	if p.Pick != nil {
		p.ListBounds = &p.Pick.Bounds
	}
	if p.ListBounds != nil {
		*p.ListBounds = image.Rect(0, len(header), width, len(header)+body)
	}
	lines := header
	switch {
	case body == 0:
	case side:
		detailWidth := min(max(width/3, 34), 48)
		if p.DetailWidth != nil {
			detailWidth = p.DetailWidth(width)
		}
		var sizes [2]int
		flex.Split(sizes[:], width, ansi.StringWidth(chrome.Divider), []flex.Track{flex.Fill(1), flex.Fixed(detailWidth)})
		if p.DetailBounds != nil {
			*p.DetailBounds = image.Rect(width-sizes[1], len(header), width, len(header)+body)
		}
		if p.ListBounds != nil {
			p.ListBounds.Max.X = sizes[0]
		}
		list, pane := p.List(sizes[0], body), p.Detail(sizes[1], body)
		for i := range body {
			lines = append(lines, list[i]+chrome.Divider+pane[i])
		}
	case stack:
		var sizes [2]int
		flex.Split(sizes[:], body, 1, []flex.Track{flex.Fill(3), flex.Fill(2)})
		rows := p.List(width, sizes[0])
		for len(rows) > 1 && strings.TrimSpace(ansi.Strip(rows[len(rows)-1])) == "" {
			rows = rows[:len(rows)-1]
		}
		if p.ListBounds != nil {
			p.ListBounds.Max.Y = len(header) + len(rows)
		}
		lines = append(lines, rows...)
		lines = append(lines, chrome.Rule.Render(strings.Repeat("─", width)))
		if p.DetailBounds != nil {
			*p.DetailBounds = image.Rect(0, len(lines), width, len(header)+body)
		}
		lines = append(lines, p.Detail(width, body-len(rows)-1)...)
	default:
		rows := p.List(width, body)
		lines = append(lines, rows...)
		lines = append(lines, make([]string, max(0, body-len(rows)))...)
	}
	lines = append(lines, footer...)
	if len(lines) > height {
		lines = append(lines[:height-1], lines[len(lines)-1])
	}
	for i, line := range lines {
		lines[i] = ansi.Truncate(line, width, "…")
	}
	return strings.Join(lines, "\n")
}
