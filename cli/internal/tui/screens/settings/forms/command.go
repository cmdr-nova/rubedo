package forms

import (
	"errors"
	"regexp"
	"strings"

	tea "charm.land/bubbletea/v2"
)

// EnvNamePattern matches valid POSIX environment variable names.
var EnvNamePattern = regexp.MustCompile(`^[A-Za-z_][A-Za-z_0-9]*$`)

// IsToggleKey reports whether msg flips a two-option toggle field.
func IsToggleKey(msg tea.Msg) bool {
	key, ok := msg.(tea.KeyPressMsg)
	if !ok {
		return false
	}
	switch key.String() {
	case "left", "right", "space":
		return true
	default:
		return false
	}
}

// SplitCommand splits a command line on spaces, honouring single and double
// quotes and backslash escapes so paths with spaces survive intact.
func SplitCommand(line string) ([]string, error) {
	var args []string
	var current strings.Builder
	var quote rune
	escaped := false
	inArg := false
	for _, r := range line {
		switch {
		case escaped:
			current.WriteRune(r)
			escaped = false
			inArg = true
		case r == '\\' && quote != '\'':
			escaped = true
			inArg = true
		case quote != 0:
			if r == quote {
				quote = 0
			} else {
				current.WriteRune(r)
			}
		case r == '\'' || r == '"':
			quote = r
			inArg = true
		case r == ' ' || r == '\t':
			if inArg {
				args = append(args, current.String())
				current.Reset()
				inArg = false
			}
		default:
			current.WriteRune(r)
			inArg = true
		}
	}
	if quote != 0 || escaped {
		return nil, errors.New("unterminated quote")
	}
	if inArg {
		args = append(args, current.String())
	}
	return args, nil
}

// JoinCommand formats a program and arguments as a single command line.
func JoinCommand(command string, args []string) string {
	if command == "" {
		return ""
	}
	parts := []string{QuoteArg(command)}
	for _, arg := range args {
		parts = append(parts, QuoteArg(arg))
	}
	return strings.Join(parts, " ")
}

// QuoteArg single-quotes an argument when it is empty or contains spaces or quotes.
func QuoteArg(arg string) string {
	if arg != "" && !strings.ContainsAny(arg, " \t'\"\\") {
		return arg
	}
	return "'" + strings.ReplaceAll(arg, "'", `'\''`) + "'"
}
