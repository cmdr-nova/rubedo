package forms

import (
	"errors"
	"regexp"
	"strings"

	tea "charm.land/bubbletea/v2"
)

// EnvNamePattern matches an environment variable's name.
var EnvNamePattern = regexp.MustCompile(`^[A-Za-z_][A-Za-z_0-9]*$`)

// IsToggleKey reports a key that flips a field with two choices.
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
// quotes and backslash escapes, without invoking a shell.
func SplitCommand(line string) ([]string, error) {
	var args []string
	var current strings.Builder
	inArg, quote, escaped := false, rune(0), false
	for _, r := range line {
		switch {
		case escaped:
			current.WriteRune(r)
			escaped = false
		case r == '\\' && quote != '\'':
			escaped, inArg = true, true
		case quote != 0:
			if r == quote {
				quote = 0
			} else {
				current.WriteRune(r)
			}
		case r == '\'' || r == '"':
			quote, inArg = r, true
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

// JoinCommand writes a program and its arguments the way SplitCommand reads
// them.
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

// QuoteArg single-quotes an argument that is empty or holds a space, quote
// or backslash.
func QuoteArg(arg string) string {
	if arg != "" && !strings.ContainsAny(arg, " \t'\"\\") {
		return arg
	}
	return "'" + strings.ReplaceAll(arg, "'", `'\''`) + "'"
}
