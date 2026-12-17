package transcript

import (
	"fmt"
	"math"

	"albedo/cli/internal/terminalui/presentation"

	"albedo/cli/internal/terminalclient/chrome"
)

// A Mood is a class of moment in a turn. Each class owns its own faces, so a
// Face always means something: what albedo is doing, or how a turn ended.
type Mood string

const (
	MoodPreparing  = "preparing"
	MoodThinking   = "thinking"
	MoodResponding = "responding"
	MoodWorking    = "working"
	MoodCompacting = "compacting"
	MoodStopping   = "stopping"
	MoodConnecting = "connecting"

	MoodDone    = "done"
	moodQuick   = "quick"
	moodLong    = "long"
	moodTired   = "tired"
	MoodFailed  = "failed"
	MoodStopped = "stopped"
)

// Faces avoid right-to-left letters. The fast pool includes combining accents;
// layout measures terminal cells rather than rune counts.
//
// A phase owns a pool of animations and each turn plays one of them. A face
// keeps its parentheses in place across frames: only eyes, mouth, and what
// follows the face move.
var animations = map[Mood][][]string{
	MoodPreparing: {{"(・・ )", "( ・・)"}},
	MoodThinking: {
		{"( ˘ω˘ )", "( ˘ω˘ ).", "( ˘ω˘ )..", "( ˘ω˘ )..."},
		{"(・ω・ )", "( ・ω・)", "(・ω・ )?", "( ・ω・)?"},
		{"(´-ω-`)", "(´･ω･`)", "(´-ω-`)", "(´･ω･`)!"},
	},
	MoodResponding: {
		{"(ˊᗜˋ )", "(ˊ-ˋ )", "( ˊᗜˋ)", "( ˊ-ˋ)"},
		{"(˶ᵔ ᗜ ᵔ˶)", "(˶ᵔ ᵕ ᵔ˶)"},
		{"(・ᗜ・)", "(・-・)", "(・ᗜ・)ﾉ", "(・-・)ﾉ"},
	},
	MoodWorking: {
		{"(˶•ᴗ•)ｶﾀ", "(˶•ᴗ•)ｶﾀｶﾀ", "(˶•ᴗ•)ｶﾀｶﾀｶﾀ"},
		{"(・_・ )", "( ・_・)", "(・ᴗ・ )✧"},
		{"(っ•ᴗ•)っ･", "(っ•ᴗ•)っ ･", "(っ•ᴗ•)っ  ･"},
		{"ヽ(･ω･)ﾉ", "ヾ(･ω･)ﾉ"},
		{"(๑•ᴗ•)", "(๑•ᴗ•)✧", "(๑•ᴗ•) ✧"},
	},
	MoodCompacting: {{"(>_<)", "(>.<)"}},
	MoodStopping:   {{"(・_・;)"}},
}

// An Outcome owns a pool of faces and each turn shows one of them.
// Additional faces come from https://wikileaks.org/ciav7p1/cms/page_17760284.html.
var faces = map[Mood][]string{
	MoodDone:    {"(˶ᵔ ᵕ ᵔ˶)", "(๑˃ᴗ˂)", "ヽ(・∀・)ﾉ", "(ᵔᴥᵔ)", "(っ˘ω˘ς)", "(◕‿◕)", "(✿◠‿◠)", "(o´ω｀o)", "☻_☻", "ᶘ ᵒᴥᵒᶅ"},
	moodQuick:   {"(・ω・)ノ", "(｀・ω・´)", "(^_−)☆", "(^▽^)"},
	moodLong:    {"(ง ˃ᴗ˂)ง", "(๑˃ᴗ˂)✧", "(ˊᗜˋ*)✧", "o(≧∀≦)o", "(ﾉ◕ヮ◕)ﾉ*:･ﾟ✧"},
	moodTired:   {"(￣ー￣;)ゞ", "(・ω・;)ゞ", "( ˘ᴗ˘ )ﾌｩ", "(´-ω-`)zzZ", "_(:3 」∠)_", "(︶ω︶)", "(-＿- )ノ", "(n˘v˘•)¬"},
	MoodFailed:  {"(╥﹏╥)", "(｡•︿•｡)", "(っ- ‸ – ς)", "(ಥ﹏ಥ)", "(╥_╥)", "☹_☹", "(ಠ~ಠ)", "(ಡ_ಡ)", "(ತಎತ)", "(ತ_ತ)", "(ಥдಥ)"},
	MoodStopped: {"(・_・;)", "(°ロ°)", "(￣□￣;)", "(ಠ_ಠ)", "(°Д°)"},
}

// Trails grow into a reserved prefix, keeping the runner in the same place.
var fastAnimations = [][]string{
	{"    ᕕ( ᐛ )ᕗ", "   εᕕ( ᐛ )ᕗ", "  ε=ᕕ( ᐛ )ᕗ", "ε=ε=ᕕ( ᐛ )ᕗ"},
	{"    ┌( •_•)┘", "   ε┌( •_•)┘", "  ε=┌( •_•)┘", "ε=ε=┌( •_•)┘"},
	{"   ┏( ^o^)┛", "  ≡┏( ^o^)┛", " =≡┏( ^o^)┛", "─=≡┏( ^o^)┛"},
	{"    ﾍ( ´∀`)ﾉ", "   εﾍ( ´∀`)ﾉ", "  ε≡ﾍ( ´∀`)ﾉ", "ε≡ε≡ﾍ( ´∀`)ﾉ"},
	{"      ( つ•̀ω•́)つ", "     ≡( つ•̀ω•́)つ", "   ─=≡( つ•̀ω•́)つ", "─=≡Σ((( つ•̀ω•́)つ"},
	{"    (ง •̀_•́)ง", "   ε(ง •̀_•́)ง", "  ε=(ง •̀_•́)ง", "ε=ε=(ง •̀_•́)ง"},
	{"    ┏( >_<)┛", "   ε┏( >_<)┛", "  ε=┏( >_<)┛", "ε=ε=┏( >_<)┛"},
}

// pick chooses from n by seed, salted by the Mood so one turn's picks for
// different moods do not move in step.
func (m Mood) pick(seed int64, n int) int {
	return m.pickSeed(uint64(max(0, seed)), n)
}

func (m Mood) pickSeed(seed uint64, n int) int {
	if n <= 0 {
		return 0
	}
	return int(min(presentation.HashString(seed, string(m))%uint64(n), math.MaxInt))
}

// Face picks a stable face for seed, so a rebuilt transcript keeps its faces.
func (m Mood) Face(seed int64) string {
	set := faces[m]
	return set[m.pick(seed, len(set))]
}

// Frame is the turn's animation at tick, one frame per chrome.FaceInterval.
func (m Mood) Frame(seed int64, tick int, fast bool) string {
	return m.frameSeed(uint64(max(0, seed)), tick, fast)
}

func (m Mood) frameSeed(seed uint64, tick int, fast bool) string {
	if m == MoodConnecting {
		return chrome.ConnectionFrame(seed, tick)
	}
	pool := animations[m]
	if fast && (m == MoodPreparing || m == MoodThinking || m == MoodResponding || m == MoodWorking) {
		pool = fastAnimations
	}
	set := pool[m.pickSeed(seed, len(pool))]
	return set[tick%len(set)]
}

// Outcome classes a finished turn by how it ended and how long it took.
func Outcome(failed, stopped bool, elapsedMs int64) Mood {
	switch {
	case stopped:
		return MoodStopped
	case failed:
		return MoodFailed
	case elapsedMs > 10*60_000:
		return moodTired
	case elapsedMs >= 3*60_000:
		return moodLong
	case elapsedMs > 0 && elapsedMs < 4_000:
		return moodQuick
	}
	return MoodDone
}

func FormatElapsed(ms int64) string {
	s := ms / 1000
	switch {
	case s < 60:
		return fmt.Sprintf("%ds", s)
	case s < 3600:
		return fmt.Sprintf("%dm %ds", s/60, s%60)
	}
	return fmt.Sprintf("%dh %dm", s/3600, s/60%60)
}

// formatGap is how long you were away, in the largest whole unit.
func formatGap(ms int64) string {
	m := ms / 60_000
	switch {
	case m < 60:
		return fmt.Sprintf("%dm later", m)
	case m < 48*60:
		return fmt.Sprintf("%dh later", m/60)
	}
	return fmt.Sprintf("%dd later", m/(24*60))
}

// AnimationSample identifies one complete animation by a representative seed.
type AnimationSample struct {
	Seed   int64
	Frames int
}

// FastAnimationSamples returns one sample for each fast-mode animation.
func (m Mood) FastAnimationSamples() []AnimationSample {
	samples := make([]AnimationSample, len(fastAnimations))
	for index, frames := range fastAnimations {
		var seed int64
		for m.pick(seed, len(fastAnimations)) != index {
			seed++
		}
		samples[index] = AnimationSample{Seed: seed, Frames: len(frames)}
	}
	return samples
}
