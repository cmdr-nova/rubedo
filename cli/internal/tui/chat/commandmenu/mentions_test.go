package commandmenu

import "testing"

// The composer must offer completion exactly where the daemon activates a
// mention (the skill_mentions contract in test/contract checks both sides).
// Each case is a draft whose cursor sits at the end; a TUI round trip per
// case would add only daemon startup to the same check.
func TestSkillMentionAtFollowsTheDaemonsProseRules(t *testing.T) {
	tests := []struct {
		name, input string
		want        bool
	}{
		{name: "quoted", input: `Use "$re`, want: true},
		{name: "emphasized", input: "Use **$re", want: true},
		{name: "after a dash", input: "Use it—$re", want: true},
		{name: "inside a word", input: "cost$re"},
		{name: "after a dollar", input: "$$re"},
		{name: "escaped", input: `\$re`},
		{name: "inline code", input: "Use `$re"},
		{name: "fence closed by a bare run", input: "```\n```  \n$re", want: true},
		{name: "fence not closed by a run with text", input: "~~~\n~~~not-a-close\n$re"},
		{name: "fence not closed by an indented run", input: "```\n    ```\n$re"},
		{name: "indented run opens no fence", input: "    ~~~\n    code\n\n$re", want: true},
		{name: "indented code", input: "    $re"},
		// The daemon reads the last line as ```$re, a fence line with text
		// after the run, which does not close the fence.
		{name: "a run before the mention closes no fence", input: "```\n```$re"},
		{name: "a run before the mention opens a fence", input: "```$re"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			mention, ok := skillMentionAt(test.input, len([]rune(test.input)))
			if ok != test.want || ok && mention.prefix != "re" {
				t.Fatalf("skillMentionAt(%q) = %+v, %v; want mention %v", test.input, mention, ok, test.want)
			}
		})
	}
}
