package agents

import (
	"testing"

	"albedo/cli/internal/testutil/tuishots"
)

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
