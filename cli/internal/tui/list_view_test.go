package tui

import (
	"fmt"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
)

// A quiet status beside the keys used to keep its place by stripping every
// label, leaving keys nobody could read.
func TestFooterKeepsLabelsOverAQuietStatus(t *testing.T) {
	hints := []hint{{"↑↓", "move"}, {"enter", "global"}, {"shift+enter", "this session"}, {"esc", "back"}}
	got := ansi.Strip(footerLine(60, hints, "4 extensions · 2 on here", false))
	if !strings.Contains(got, "enter global") || strings.Contains(got, "extensions") {
		t.Fatalf("footer = %q, want labelled keys without the count", got)
	}
}

// A list scrolled into a group used to show its rows under "···", with no
// heading saying whose rows they were.
func TestScrolledListKeepsTheGroupHeading(t *testing.T) {
	l := newListView("")
	var rows []listEntry
	for _, group := range []string{"alpha", "beta"} {
		for i := range 8 {
			rows = append(rows, listEntry{key: fmt.Sprint(group, i), section: group, name: fmt.Sprint(group, " row ", i)})
		}
	}
	l.setRows(rows)
	l.Cursor = 12
	got := ansi.Strip(l.list(70, 8)[0])
	if !strings.Contains(got, "beta") {
		t.Fatalf("top line = %q, want the beta heading", got)
	}
}

// Without a cap, a long name padded every short row past the list's edge,
// and the frame cut each of them with a stray "…".
func TestShortRowsBesideALongNameKeepTheirEnd(t *testing.T) {
	l := newListView("")
	l.setRows([]listEntry{{key: "a", name: strings.Repeat("long ", 20)}, {key: "b", name: "ship it"}})
	if got := ansi.Strip(l.list(60, 3)[1]); ansi.StringWidth(got) > 60 || strings.Contains(got, "…") {
		t.Fatalf("short row = %q, want it whole and inside 60 columns", got)
	}
}

// The stacked pane used to keep a fixed 2/5 of the body, cutting its own
// last lines while a two-row list sat above blank rows.
func TestStackedPaneTakesTheRowsAShortListLeaves(t *testing.T) {
	l := newListView("")
	l.setRows([]listEntry{{key: "a", name: "one", detail: func(int) []string {
		var lines []string
		for i := range 10 {
			lines = append(lines, fmt.Sprint("fact ", i))
		}
		return lines
	}}, {key: "b", name: "two"}})
	got := ansi.Strip(l.frame("t", "", " esc back").view(80, 24))
	if !strings.Contains(got, "fact 9") {
		t.Fatalf("the pane lost its last fact:\n%s", got)
	}
}

// A window that would end on a heading used to scroll forward past it,
// pushing the group above the cursor off the screen when backing up one
// row would do.
func TestWindowBacksUpRatherThanSkippingAGroup(t *testing.T) {
	l := newListView("")
	var rows []listEntry
	for _, section := range []string{"first", "second", "third"} {
		for i := range 3 {
			rows = append(rows, listEntry{key: fmt.Sprint(section, i), section: section, name: fmt.Sprint(section, " row ", i)})
		}
	}
	l.setRows(rows)
	l.Cursor = 3
	got := ansi.Strip(strings.Join(l.list(70, 9), "\n"))
	if !strings.Contains(got, "first row 0") {
		t.Fatalf("window lost the first group:\n%s", got)
	}
}

// Rows with nothing beside them used to be cut at a third of the width.
func TestNameAloneUsesTheWidth(t *testing.T) {
	l := newListView("")
	name := "add a retry to the webhook sender and its queue"
	l.setRows([]listEntry{{key: "a", name: name}})
	if got := ansi.Strip(l.list(70, 3)[0]); !strings.Contains(got, name) {
		t.Fatalf("row = %q, want the whole name", got)
	}
}
