package agents

import (
	"albedo/cli/internal/testutil/tuishots"
	"testing"
)

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
