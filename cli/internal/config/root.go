package config

import (
	"io/fs"
	"os"
	"path/filepath"
)

func isAlbedoRoot(dir string) bool {
	if dir == "" {
		return false
	}
	root := os.DirFS(dir)
	for _, marker := range []string{"apps/albedo/gleam.toml", "apps/albedo/src/albedo.gleam"} {
		if _, err := fs.Stat(root, marker); err != nil {
			return false
		}
	}
	return true
}

func executableRoot() string {
	executable, err := os.Executable()
	if err != nil {
		return ""
	}
	if resolved, err := filepath.EvalSymlinks(executable); err == nil {
		executable = resolved
	}
	// Check exe/../.. (e.g. repo/cli/bin/albedo -> repo)
	parent2 := filepath.Dir(filepath.Dir(executable))
	if isAlbedoRoot(parent2) {
		return parent2
	}
	parent3 := filepath.Dir(parent2)
	if isAlbedoRoot(parent3) {
		return parent3
	}
	return ""
}

func ancestorRoot(start string) string {
	current := start
	for {
		if isAlbedoRoot(current) {
			return current
		}
		parent := filepath.Dir(current)
		if parent == current {
			return ""
		}
		current = parent
	}
}

func ProjectRoot(buildRoot string) string {
	if env := os.Getenv("ALBEDO_ROOT"); env != "" && isAlbedoRoot(env) {
		return env
	}
	if root := executableRoot(); root != "" {
		return root
	}
	if buildRoot != "" && isAlbedoRoot(buildRoot) {
		return buildRoot
	}
	if cwd, err := os.Getwd(); err == nil {
		if root := ancestorRoot(cwd); root != "" {
			return root
		}
	}
	if buildRoot != "" {
		return buildRoot
	}
	cwd, _ := os.Getwd()
	return cwd
}
