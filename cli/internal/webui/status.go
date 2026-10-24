package webui

import (
	"encoding/json"
	"os"
	"path/filepath"

	"albedo/cli/internal/config"
)

// Status is the daemon's latest web startup observation, without a sign-in key.
type Status struct {
	Error     string   `json:"error"`
	Allow     []string `json:"allow"`
	Port      int      `json:"port"`
	DaemonPID int      `json:"daemon_pid"`
	ChildPID  int      `json:"child_pid"`
	Sequence  int64    `json:"sequence"`
	Local     bool     `json:"local"`
}

func ReadStatus() (Status, error) {
	data, err := os.ReadFile(filepath.Join(config.HomeDir(), "web-status.json"))
	if err != nil {
		return Status{}, err
	}
	var status Status
	err = json.Unmarshal(data, &status)
	return status, err
}
