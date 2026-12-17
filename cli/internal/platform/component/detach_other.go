//go:build !unix

package component

import (
	"os/exec"
)

// Detach lets a background companion survive the launching terminal on Unix.
func Detach(cmd *exec.Cmd) {}
