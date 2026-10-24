package webui

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"albedo/cli/internal/config"
)

func KeyPath() string { return filepath.Join(config.HomeDir(), "web-key") }

// LaunchKey reads the private sign-in key, creating it if absent.
func LaunchKey() (string, error) {
	key, err := readKey(KeyPath())
	if !errors.Is(err, os.ErrNotExist) {
		return key, err
	}
	key, err = newKey()
	if err != nil {
		return "", err
	}
	if err = publishKey(key, false); err != nil {
		return "", err
	}
	return readKey(KeyPath())
}

// RotateKey invalidates every existing launch link and browser cookie.
func RotateKey() (string, error) {
	key, err := newKey()
	if err != nil {
		return "", err
	}
	if err = publishKey(key, true); err != nil {
		return "", err
	}
	return key, nil
}

func publishKey(key string, replace bool) error {
	path := KeyPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".web-key-")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err = tmp.WriteString(key); err != nil {
		tmp.Close()
		return err
	}
	if err = tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err = tmp.Close(); err != nil {
		return err
	}
	if replace {
		return os.Rename(tmp.Name(), path)
	}
	// Link publishes a complete key without replacing a concurrent creator's.
	if err = os.Link(tmp.Name(), path); errors.Is(err, os.ErrExist) {
		return nil
	}
	return err
}

func newKey() (string, error) {
	raw := make([]byte, 24)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw), nil
}

func readKey(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() || info.Size() != 48 {
		return "", fmt.Errorf("invalid web sign-in key in %s", path)
	}
	if info.Mode().Perm() != 0o600 {
		return "", fmt.Errorf("web sign-in key must have mode 0600: %s", path)
	}
	data, err := io.ReadAll(io.LimitReader(file, 49))
	if err != nil {
		return "", err
	}
	if _, err = hex.DecodeString(string(data)); err != nil || len(data) != 48 {
		return "", fmt.Errorf("invalid web sign-in key in %s", path)
	}
	return string(data), nil
}

// UsePersistentKey reads the home's sign-in key, including later rotations.
func (s *Server) UsePersistentKey() error {
	key, err := LaunchKey()
	if err != nil {
		return err
	}
	s.key, s.keyPath = key, KeyPath()
	return nil
}
