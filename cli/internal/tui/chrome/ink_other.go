//go:build !(darwin || dragonfly || freebsd || linux || netbsd || openbsd)

package chrome

func queryColors() (string, error) { return "", nil }
