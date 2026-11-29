//go:build !linux

package cli

// openPidfd has no PID-bound handle outside Linux, so a gateway is asked to
// stop itself instead (webui.RequestStop).
func openPidfd(int) (processHandle, error) { return nil, errNoProcessHandle }
