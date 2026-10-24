package tui

import (
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
)

func TestPythonCellTitle(t *testing.T) {
	tests := []struct {
		name     string
		input    string
		expected string
	}{
		{
			name:     "single hash comment",
			input:    "# find which go files label python cells\nprint(1)",
			expected: "find which go files label python cells",
		},
		{
			name:     "multiple hashes comment",
			input:    "### heading title\nprint(1)",
			expected: "heading title",
		},
		{
			name:     "leading whitespace before hash",
			input:    "   # indented comment\nprint(1)",
			expected: "indented comment",
		},
		{
			name:     "no space after hash",
			input:    "#compact_comment\nprint(1)",
			expected: "compact_comment",
		},
		{
			name:     "shebang falls back to first code line",
			input:    "#!/usr/bin/env python3\nprint(1)",
			expected: "print(1)",
		},
		{
			name:     "shebang only",
			input:    "#!/usr/bin/env python3",
			expected: "#!/usr/bin/env python3",
		},
		{
			name:     "empty comment falls back to code line",
			input:    "#\nprint(1)",
			expected: "print(1)",
		},
		{
			name:     "empty comment with spaces falls back to code line",
			input:    "#   \nprint(1)",
			expected: "print(1)",
		},
		{
			name:     "docstring on line 1 treated as code",
			input:    "\"\"\"# markdown heading\nbody\"\"\"",
			expected: "\"\"\"# markdown heading",
		},
		{
			name:     "code without comment",
			input:    "\n\nimport os\nprint(1)",
			expected: "import os",
		},
		{
			name:     "windows CRLF line endings",
			input:    "\r\n# windows title\r\nx = 1\r\n",
			expected: "windows title",
		},
		{
			name:     "wide unicode and combining characters",
			input:    "# 東京e\u0301界\nprint(1)",
			expected: "東京e\u0301界",
		},
		{
			name:     "empty string",
			input:    "",
			expected: "",
		},
		{
			name:     "whitespace only",
			input:    "   \n  \t  \n",
			expected: "",
		},
		{
			name:     "only empty comments",
			input:    "#\n#",
			expected: "#",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			actual := pythonCellTitle(tc.input)
			if actual != tc.expected {
				t.Errorf("pythonCellTitle(%q) = %q, want %q", tc.input, actual, tc.expected)
			}
		})
	}
}

func TestPythonBurstLabelWithTitle(t *testing.T) {
	code := "# " + strings.Repeat("界", 30) + "\nprint(1)"
	label := pyLabel(code)
	if ansi.StringWidth(label) > 48 || !strings.HasSuffix(label, "…") {
		t.Fatalf("long title burst label not properly truncated: %q (width %d)", label, ansi.StringWidth(label))
	}
}
