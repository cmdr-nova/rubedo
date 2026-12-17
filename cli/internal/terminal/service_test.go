package terminal

import (
	"strings"
	"testing"

	"pgregory.net/rapid"

	"albedo/cli/internal/testutil/property"
)

// TestConfirmedReadsOnlyTheAnswer generates answers to a y/N question with
// the terminal's replies to earlier queries (background colour, cursor
// position) in front, case and surrounding space varied. Only y or yes may
// confirm a destructive command, whatever noise came before the answer.
func TestConfirmedReadsOnlyTheAnswer(t *testing.T) {
	noises := []string{"", "\x1b]11;rgb:1e1e/1e1e/2e2e\x1b\\", "\x1b[24;1R", "\x1b]10;rgb:ffff/ffff/ffff\x07", "\x1b[?62;c"}
	answers := []string{"y", "yes", "n", "no", "", "yep", "ye", "yess", "y y", "si"}
	property.Check(t, func(t *rapid.T) {
		var written strings.Builder
		for _, noise := range rapid.SliceOfN(rapid.SampledFrom(noises), 0, 3).Draw(t, "noise") {
			written.WriteString(noise)
		}
		answer := rapid.SampledFrom(answers).Draw(t, "answer")
		cased := answer
		if rapid.Bool().Draw(t, "upper") {
			cased = strings.ToUpper(answer)
		}
		written.WriteString(rapid.SampledFrom([]string{"", " ", "\t"}).Draw(t, "before") + cased + rapid.SampledFrom([]string{"", "\n", " \r\n"}).Draw(t, "after"))
		want := answer == "y" || answer == "yes"
		if got := Confirmed(written.String()); got != want {
			t.Fatalf("Confirmed(%q) = %v, want %v", written.String(), got, want)
		}
	})
}
