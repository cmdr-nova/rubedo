// mentioncheck answers where the TUI composer offers skill completion, for the
// skill_mentions contract (robot-docs/testing.md#cross-language-contracts).
//
// It reads one batch per line on stdin, a JSON array of {"text", "cursor"}
// cases with the cursor in runes, and writes one line per batch: for each case,
// null when no completion is offered, else {"prefix", "start", "end"} in runes.
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"

	"albedo/cli/internal/tui/chat/commandmenu"
)

type query struct {
	Text   string `json:"text"`
	Cursor int    `json:"cursor"`
}

type mention struct {
	Prefix string `json:"prefix"`
	Start  int    `json:"start"`
	End    int    `json:"end"`
}

func main() {
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 1<<16), 1<<26)
	out := bufio.NewWriter(os.Stdout)
	for scanner.Scan() {
		var batch []query
		if err := json.Unmarshal(scanner.Bytes(), &batch); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		answers := make([]*mention, len(batch))
		for i, q := range batch {
			if prefix, start, end, ok := commandmenu.SkillMentionAt(q.Text, q.Cursor); ok {
				answers[i] = &mention{Prefix: prefix, Start: start, End: end}
			}
		}
		encoded, err := json.Marshal(answers)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		_, _ = out.Write(append(encoded, '\n'))
		_ = out.Flush()
	}
}
