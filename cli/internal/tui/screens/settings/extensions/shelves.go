package extensions

import (
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

type extensionShelf struct{ key, name, note string }

var extensionShelves = []extensionShelf{
	{"memory", "memory", "one at a time"},
	{"reach", "reach", ""},
	{"channels", "channels", ""},
	{"providers", "providers", ""},
	{"builtins", "builtins", ""},
}

func memoryStrategy(ext ExtensionItem) bool {
	return ext.Shelf == "memory" && ext.Name != "notes"
}

func (m *Picker) rebuildShelves() {
	var rows []widgets.ListRow
	filtered := strings.TrimSpace(m.FilterText()) != ""
	for _, shelf := range extensionShelves {
		items := m.shelfItems(shelf.key)
		if len(items) == 0 {
			continue
		}
		foldable := shelf.key == "providers" || shelf.key == "builtins"
		open := (shelf.key == "providers" && m.providersOpen) || (shelf.key == "builtins" && m.builtinsOpen)
		if foldable {
			rows = append(rows, foldableShelfEntry(shelf, items, open, filtered))
		}
		for _, ext := range items {
			row := m.extensionEntry(ext)
			row.Group = shelf.key
			row.Hidden = foldable && !open
			rows = append(rows, row)
		}
	}
	m.GroupTitle = shelfGroupTitle
	m.SetRows(rows)
}

func (m *Picker) shelfItems(key string) []ExtensionItem {
	var items []ExtensionItem
	for _, ext := range m.Extensions {
		if ext.Shelf == key || (ext.Shelf == "" && key == "reach") {
			items = append(items, ext)
		}
	}
	// Notes is a layer after the mutually exclusive strategies.
	if key == "memory" {
		slices.SortStableFunc(items, func(a, b ExtensionItem) int {
			if a.Name == "notes" && b.Name != "notes" {
				return 1
			}
			if b.Name == "notes" && a.Name != "notes" {
				return -1
			}
			return 0
		})
	}
	return items
}

func foldableShelfEntry(shelf extensionShelf, items []ExtensionItem, open, filtered bool) widgets.ListRow {
	on, own := 0, 0
	for _, ext := range items {
		if ext.GlobalEnabled {
			on++
		}
		if ext.Overridden {
			own++
		}
	}
	global := fmt.Sprintf("%d on", on)
	if on == len(items) {
		global = "all on"
	}
	here := "·"
	if own > 0 {
		here = fmt.Sprintf("%d own", own)
	}
	arrow := "▸"
	if open {
		arrow = "▾"
	}
	name := fmt.Sprintf("%s %s %d", arrow, shelf.name, len(items))
	return widgets.ListRow{
		Key: "shelf:" + shelf.key, Group: shelf.key, Name: shelf.name, Heading: true,
		Draw: func(width int, _ []int) string {
			if open || filtered {
				return shelfColumns(name, shelf.note, "global", "this session", width, true)
			}
			return shelfColumns(name, shelf.note, global, here, width, true)
		},
		Detail: func(width int) []string {
			lines := widgets.PaneTitle(shelf.name, shelf.note, width)
			if shelf.key == "builtins" {
				lines = append(lines, widgets.PaneNote("Turning one off also turns off what needs it.", width)...)
			}
			return append(lines, widgets.PaneNote("Enter opens or closes this shelf. Search includes its extensions while folded.", width)...)
		},
	}
}

func shelfGroupTitle(group string, width int) string {
	for _, shelf := range extensionShelves {
		if shelf.key == group {
			if group == "providers" || group == "builtins" {
				return ""
			}
			return "  " + shelfColumns(shelf.name, shelf.note, "global", "this session", max(1, width-3), true)
		}
	}
	return ""
}

func (m *Picker) extensionEntry(ext ExtensionItem) widgets.ListRow {
	name := extensionTitle(ext)
	if ext.Name == "notes" {
		name = "+ " + name
	}
	global, here := stateLead(ext.GlobalEnabled), chrome.DefaultStyles.Faint.Render("·")
	if memoryStrategy(ext) {
		global = memoryDot(ext.GlobalEnabled)
	}
	if ext.Overridden {
		here = stateLead(ext.Enabled)
		if memoryStrategy(ext) {
			here = memoryDot(ext.Enabled)
		}
		here = chrome.DefaultStyles.Bold.Render(here)
	}
	return widgets.ListRow{
		ActionAt: shelfAction, Key: ext.Name, Name: name, Desc: ext.Summary,
		Search: slices.Concat([]string{ext.Name, ext.Description, ext.Shelf}, ext.Plugins, ext.Requires),
		Draw: func(width int, hits []int) string {
			style := chrome.DefaultStyles.Bold.UnsetBold()
			if ext.Quarantined != "" {
				style = chrome.DefaultStyles.Error
			}
			label := widgets.MarkedCell(name, hits, min(17, max(1, width-22)), style)
			return shelfColumns(label, ext.Summary, global, here, width, false)
		},
		Detail: func(width int) []string { return m.extensionDetails(ext, "", width) },
	}
}

func memoryDot(on bool) string {
	if on {
		return chrome.DefaultStyles.Success.Render("●")
	}
	return chrome.DefaultStyles.Faint.Render("○")
}

// shelfColumns keeps both scope columns when the summary no longer fits.
const globalW, hereW = 6, 12

func shelfAction(x, width int) chrome.Hint {
	global := max(1, width-globalW-hereW-3) + 2
	switch {
	case x >= global && x < global+globalW:
		return chrome.Hint{Key: "enter", Does: "global"}
	case x > global+globalW && x < width:
		return chrome.Hint{Key: "shift+enter", Does: "this session"}
	}
	return chrome.Hint{}
}

func shelfColumns(name, summary, global, here string, width int, heading bool) string {
	leftW := max(1, width-globalW-hereW-3)
	nameW := min(17, leftW)
	if heading {
		nameW = min(ansi.StringWidth(name), leftW)
	}
	left := chrome.Cell(name, nameW, false)
	if heading {
		left = chrome.DefaultStyles.Bold.Render(left)
	}
	room := leftW - nameW - 2
	if summary != "" && room >= 12 {
		left += chrome.DefaultStyles.Faint.Render("  " + ansi.Truncate(summary, room, "…"))
	}
	left += strings.Repeat(" ", max(0, leftW-ansi.StringWidth(left)))
	return left + "  " + chrome.Cell(global, globalW, false) + " " + chrome.Cell(here, hereW, false)
}
