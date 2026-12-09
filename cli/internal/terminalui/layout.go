// Package terminalui lays out the terminal client's screens.
package terminalui

import (
	"cmp"
	"image"
	"strings"

	"charm.land/lipgloss/v2"

	"bloomfx.dev/bloom/flex"
	"github.com/charmbracelet/x/ansi"
)

type Rows func(width, height int) []string

// RowPick maps a pointer cell to navigation within the visible list. Renderers
// record only selectable rows, after headers, clipping and overflow markers.
type RowPick struct {
	rows           map[int]int
	SelectedAction func(x int) (key, description string)
	Bounds         image.Rectangle
	Offset         int
}

type RowTarget struct {
	Action, Description string
	Steps               int
}

func (p *RowPick) Row(y, index, cursor int) {
	if p == nil {
		return
	}
	y += p.Offset
	if index < 0 {
		delete(p.rows, y)
		return
	}
	if p.rows == nil {
		p.rows = make(map[int]int)
	}
	p.rows[y] = index - cursor
}

func (p *RowPick) Hit(point image.Point) *RowTarget {
	if p == nil || !point.In(p.Bounds) {
		return nil
	}
	steps, ok := p.rows[point.Y-p.Bounds.Min.Y]
	if !ok {
		return nil
	}
	target := &RowTarget{Steps: steps}
	if steps == 0 && p.SelectedAction != nil {
		target.Action, target.Description = p.SelectedAction(point.X - p.Bounds.Min.X)
	}
	return target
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

const (
	SideWidth  = 96
	SideHeight = 14
)

func (p Page) wrapNotices(width, limit int) []string {
	var notices []string
	for _, message := range p.Notices[max(0, len(p.Notices)-limit):] {
		notices = append(notices, strings.Split(ansi.Wrap(message, width, ""), "\n")...)
	}
	return notices[max(0, len(notices)-limit):]
}

func (p Page) configureBounds(headerLen, width, body int) Page {
	if p.DetailBounds != nil {
		*p.DetailBounds = image.Rectangle{}
	}
	if p.Pick != nil {
		p.ListBounds = &p.Pick.Bounds
	}
	if p.ListBounds != nil {
		*p.ListBounds = image.Rect(0, headerLen, width, headerLen+body)
	}
	return p
}

func fitPageLines(lines []string, width, height int) []string {
	if len(lines) > height {
		lines = append(lines[:height-1], lines[len(lines)-1])
	}
	for i, line := range lines {
		lines[i] = ansi.Truncate(line, width, "…")
	}
	return lines
}

func (p Page) Render(width, height int, chrome Chrome) string {
	width, height = max(1, cmp.Or(width, 80)), max(1, cmp.Or(height, 24))
	header := p.buildHeader(width, height, chrome)
	footer := strings.Split(p.Footer, "\n")
	if height >= 12 {
		footer = append([]string{""}, footer...)
	}
	// Keep the latest notices and reserve at least one row for the selection.
	limit := max(0, height-len(header)-len(footer)-1)
	header = append(header, p.wrapNotices(width, limit)...)
	body := max(0, height-len(header)-len(footer))
	side := p.Detail != nil && width >= SideWidth && height >= SideHeight
	stack := p.Detail != nil && !side && body >= 12
	if !side && !stack && p.Summary != "" && height >= 16 && body > 1 {
		footer = append([]string{" " + p.Summary}, footer...)
		body--
	}
	p = p.configureBounds(len(header), width, body)
	lines := p.renderBody(header, width, body, side, stack, chrome)
	lines = append(lines, footer...)
	return strings.Join(fitPageLines(lines, width, height), "\n")
}

func (p Page) buildHeader(width, height int, chrome Chrome) []string {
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
	return header
}

func (p Page) renderBody(header []string, width, body int, side, stack bool, chrome Chrome) []string {
	switch {
	case body == 0:
		return header
	case side:
		return p.renderSideBody(header, width, body, chrome)
	case stack:
		return p.renderStackBody(header, width, body, chrome)
	default:
		rows := p.List(width, body)
		header = append(header, rows...)
		return append(header, make([]string, max(0, body-len(rows)))...)
	}
}

func (p Page) renderSideBody(header []string, width, body int, chrome Chrome) []string {
	detailWidth := min(max(width/3, 34), 48)
	if p.DetailWidth != nil {
		detailWidth = p.DetailWidth(width)
	}
	var sizes [2]int
	flex.Split(sizes[:], width, ansi.StringWidth(chrome.Divider), []flex.Track{flex.Fill(1), flex.Fixed(detailWidth)}, flex.ShrinkByBasis)
	if p.DetailBounds != nil {
		*p.DetailBounds = image.Rect(width-sizes[1], len(header), width, len(header)+body)
	}
	if p.ListBounds != nil {
		p.ListBounds.Max.X = sizes[0]
	}
	list, pane := p.List(sizes[0], body), p.Detail(sizes[1], body)
	for i := range body {
		header = append(header, list[i]+chrome.Divider+pane[i])
	}
	return header
}

func (p Page) renderStackBody(header []string, width, body int, chrome Chrome) []string {
	headerLen := len(header)
	var sizes [2]int
	flex.Split(sizes[:], body, 1, []flex.Track{flex.Fill(3), flex.Fill(2)}, flex.ShrinkByBasis)
	rows := p.List(width, sizes[0])
	for len(rows) > 1 && strings.TrimSpace(ansi.Strip(rows[len(rows)-1])) == "" {
		rows = rows[:len(rows)-1]
	}
	if p.ListBounds != nil {
		p.ListBounds.Max.Y = headerLen + len(rows)
	}
	header = append(header, rows...)
	header = append(header, chrome.Rule.Render(strings.Repeat("─", width)))
	if p.DetailBounds != nil {
		*p.DetailBounds = image.Rect(0, len(header), width, headerLen+body)
	}
	return append(header, p.Detail(width, body-len(rows)-1)...)
}
