//go:build !linux

package processwatch

// Open has no PID-bound handle outside Linux, so a gateway is asked to
// stop itself instead (webui.RequestStop).
func Open(int) (Handle, error) { return nil, ErrUnavailable }
