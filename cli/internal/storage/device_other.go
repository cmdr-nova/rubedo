//go:build !darwin

package storage

// deviceID is the type of syscall.Stat_t.Dev, so a file identity keeps the
// device number without a conversion.
type deviceID = uint64
