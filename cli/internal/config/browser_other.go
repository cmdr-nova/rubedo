//go:build !windows

package config

// shellOpen is reached only on Windows.
func shellOpen(string) {}
