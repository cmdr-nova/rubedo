package localdaemon

import "syscall"

// redirect makes descriptor to refer to from's file. linux/arm64 has no dup2
// system call, so every Linux build uses dup3.
func redirect(from, to int) error { return syscall.Dup3(from, to, 0) }
