//go:build unix && !linux

package localdaemon

import "syscall"

// redirect makes descriptor to refer to from's file.
func redirect(from, to int) error { return syscall.Dup2(from, to) }
