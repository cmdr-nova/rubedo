//go:build !unix

package localdaemon

import "testing"

// The startup helper needs a Unix executable wrapper, so it never runs here.
func openHelperGate(*testing.T) {}

func enterHelperGate() {}
