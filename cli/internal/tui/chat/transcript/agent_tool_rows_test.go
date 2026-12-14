// An external agent's own tool says what it did in its title. The row and
// the card must show it, since the tool's name alone ("run_command") does
// not, and a failed one must read as failed.
package transcript

import (
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
)

func TestAgentToolRowsShowTheirTitle(t *testing.T) {
	entry := Entry{
		Kind: EntryTool, ToolName: "run_command", ToolTitle: "Run cargo test", ToolArgs: map[string]any{"command": "cargo test"},
		ToolResult: "error: could not compile", ToolStatus: "failed",
	}
	row := ansi.Strip(toolRow(entry, ToolFailed(entry), "12:00", 120))
	if !strings.Contains(row, "run_command · Run cargo test") || !strings.Contains(row, "failed · 12:00") {
		t.Errorf("the row reads %q", row)
	}
	header := ansi.Strip(toolCardHeader(entry, ToolFailed(entry), 100))
	if !strings.Contains(header, "✗ run_command") || !strings.Contains(header, "Run cargo test") || !strings.Contains(header, "failed") {
		t.Errorf("the card header reads %q", header)
	}

	untitled := entry
	untitled.ToolTitle, untitled.ToolStatus = "", "completed"
	if row := ansi.Strip(toolRow(untitled, ToolFailed(untitled), "", 120)); !strings.HasPrefix(row, "run_command ·") || strings.Contains(row, "failed") {
		t.Errorf("an untitled tool that worked reads %q", row)
	}

	// A cell's title is its first line of code, which its card shows already.
	cell := Entry{Kind: EntryTool, ToolName: "python", ToolTitle: "count the callers", ToolArgs: map[string]any{"code": "# count the callers\nprint(1)"}, ToolStatus: "completed"}
	if header := ansi.Strip(toolCardHeader(cell, false, 100)); strings.Contains(header, "count the callers") {
		t.Errorf("a cell's header repeats its title: %q", header)
	}
}
