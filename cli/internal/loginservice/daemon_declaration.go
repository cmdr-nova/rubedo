package loginservice

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode"
)

const (
	declarationLimit        = 64 * 1024
	declarationSymlinkLimit = 40
)

type declarationLink struct {
	info       os.FileInfo
	path, text string
}

// DeclarationSnapshot records identity as well as content. It grants no file ownership.
type DeclarationSnapshot struct {
	path   string
	links  []declarationLink
	target string
	info   os.FileInfo
	data   []byte
}

func resolveDeclaration(path string) (*DeclarationSnapshot, error) {
	absolute, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	snapshot := &DeclarationSnapshot{path: absolute}
	pending := strings.Split(strings.TrimPrefix(absolute, string(filepath.Separator)), string(filepath.Separator))
	current := string(filepath.Separator)
	for len(pending) > 0 {
		component := pending[0]
		pending = pending[1:]
		if component == "" || component == "." {
			continue
		}
		if component == ".." {
			current = filepath.Dir(current)
			continue
		}
		current = filepath.Join(current, component)
		info, err := os.Lstat(current)
		if err != nil {
			return nil, err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			if len(snapshot.links) >= declarationSymlinkLimit {
				return nil, errors.New("declaration has too many symlinks or a cycle")
			}
			link, err := os.Readlink(current)
			if err != nil {
				return nil, err
			}
			snapshot.links = append(snapshot.links, declarationLink{info: info, path: current, text: link})
			if filepath.IsAbs(link) {
				current = string(filepath.Separator)
			} else {
				current = filepath.Dir(current)
			}
			pending = append(strings.Split(link, string(filepath.Separator)), pending...)
		} else if len(pending) == 0 {
			if !info.Mode().IsRegular() {
				return nil, errors.New("declaration target is not a regular file")
			}
			snapshot.target, snapshot.info = current, info
		} else if !info.IsDir() {
			return nil, errors.New("declaration path component is not a directory")
		}
	}
	if snapshot.info == nil {
		return nil, errors.New("declaration has no regular target")
	}
	return snapshot, nil
}

func sameDeclarationIdentity(a, b *DeclarationSnapshot) bool {
	if a == nil || b == nil || a.path != b.path || a.target != b.target || !os.SameFile(a.info, b.info) || len(a.links) != len(b.links) {
		return false
	}
	for i, link := range a.links {
		other := b.links[i]
		if link.path != other.path || link.text != other.text || !os.SameFile(link.info, other.info) {
			return false
		}
	}
	return true
}

func readDeclarationSnapshot(path string) (*DeclarationSnapshot, error) {
	before, err := resolveDeclaration(path)
	if err != nil {
		return nil, err
	}
	file, err := os.Open(before.target)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || !os.SameFile(before.info, info) {
		return nil, errors.New("declaration changed while opening")
	}
	data, err := io.ReadAll(io.LimitReader(file, declarationLimit+1))
	if err != nil {
		return nil, err
	}
	if len(data) > declarationLimit {
		return nil, errors.New("declaration exceeds 64 KiB")
	}
	after, err := resolveDeclaration(path)
	if err != nil || !sameDeclarationIdentity(before, after) {
		return nil, errors.New("declaration changed while reading")
	}
	// Read a second time so an in-place edit during the first read is not accepted.
	second, err := os.Open(after.target)
	if err != nil {
		return nil, err
	}
	secondInfo, statErr := second.Stat()
	again, readErr := io.ReadAll(io.LimitReader(second, declarationLimit+1))
	second.Close()
	final, finalErr := resolveDeclaration(path)
	if statErr != nil || readErr != nil || finalErr != nil || !os.SameFile(info, secondInfo) || !sameDeclarationIdentity(before, final) || !bytes.Equal(data, again) {
		return nil, errors.New("declaration changed while reading")
	}
	before.data = bytes.Clone(data)
	return before, nil
}

func (s DaemonUnit) DeclarationUnchanged(snapshot *DeclarationSnapshot) bool {
	if snapshot == nil {
		return false
	}
	current, err := readDeclarationSnapshot(s.path)
	return err == nil && sameDeclarationIdentity(snapshot, current) && bytes.Equal(snapshot.data, current.data)
}

func declarationExecutable(executable string) bool {
	return filepath.IsAbs(executable) && filepath.Base(executable) == "albedo" && filepath.Base(filepath.Dir(executable)) == "bin" && !strings.ContainsFunc(executable, unicode.IsControl)
}

func declarationValue(value string) (string, error) {
	if value == "" || strings.ContainsFunc(value, unicode.IsControl) {
		return "", errors.New("empty or control-containing declaration value")
	}
	var result strings.Builder
	for i := 0; i < len(value); i++ {
		if value[i] == '%' {
			if i+1 >= len(value) || value[i+1] != '%' {
				return "", errors.New("unsupported unit specifier")
			}
			i++
		}
		result.WriteByte(value[i])
	}
	return result.String(), nil
}

func declarationWord(value string) (string, error) {
	if strings.HasPrefix(value, `"`) {
		if len(value) < 2 || value[len(value)-1] != '"' {
			return "", errors.New("unterminated unit word")
		}
		var decoded strings.Builder
		for i := 1; i < len(value)-1; i++ {
			c := value[i]
			switch c {
			case '\\':
				i++
				if i >= len(value)-1 || (value[i] != '\\' && value[i] != '"') {
					return "", errors.New("unsupported unit escape")
				}
				c = value[i]
			case '"':
				return "", errors.New("extra unit word")
			}
			decoded.WriteByte(c)
		}
		return declarationValue(decoded.String())
	}
	if strings.ContainsAny(value, " \t\"'\\") {
		return "", errors.New("unsupported unquoted unit word")
	}
	return declarationValue(value)
}

func (s DaemonUnit) parseDeclaration(data []byte) (Definition, error) {
	definition := Definition{Environment: map[string]string{}}
	expected := map[string]map[string]string{
		"Unit":    {"Description": "albedo daemon", "StartLimitIntervalSec": "60", "StartLimitBurst": "5"},
		"Service": {"Type": "exec", "KillMode": "process", "Restart": "on-failure", "RestartSec": "3", "RestartPreventExitStatus": "75", "TimeoutStopSec": "45", "StandardOutput": "append:" + filepath.Join(s.home, "daemon.log"), "StandardError": "append:" + filepath.Join(s.home, "daemon.log")},
		"Install": {"WantedBy": "default.target"},
	}
	seenSections := map[string]bool{}
	seen := map[string]bool{}
	section := ""
	for line := range strings.SplitSeq(string(data), "\n") {
		if line == "" || strings.TrimSpace(line) == "" {
			continue
		}
		if strings.HasPrefix(strings.TrimSpace(line), "#") || strings.HasPrefix(strings.TrimSpace(line), ";") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = line[1 : len(line)-1]
			if expected[section] == nil || seenSections[section] {
				return definition, errors.New("unsupported or repeated unit section")
			}
			seenSections[section] = true
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok || value == "" || section == "" || strings.ContainsFunc(value, unicode.IsControl) {
			return definition, errors.New("unsupported unit assignment")
		}
		if section == "Service" && key == "Environment" {
			assignment, err := declarationWord(value)
			if err != nil {
				return definition, err
			}
			name, content, assigned := strings.Cut(assignment, "=")
			if !assigned || content == "" || (name != "ALBEDO_HOME" && name != "PATH" && name != "ALBEDO_DAEMON" && name != "ALBEDO_ROOT") {
				return definition, errors.New("unsupported unit environment")
			}
			if _, duplicate := definition.Environment[name]; duplicate {
				return definition, errors.New("duplicate unit environment")
			}
			definition.Environment[name] = content
			continue
		}
		identity := section + "." + key
		if seen[identity] {
			return definition, errors.New("duplicate unit directive")
		}
		seen[identity] = true
		if section == "Service" && key == "ExecStart" {
			command, serves := strings.CutSuffix(value, " daemon --serve")
			if !serves {
				return definition, errors.New("unsupported declaration command")
			}
			literal, prefixed := strings.CutPrefix(command, ":")
			if !prefixed || !strings.HasPrefix(literal, `"`) {
				return definition, errors.New("declaration command requires a literal quoted executable")
			}
			executable, err := declarationWord(literal)
			if err != nil || !declarationExecutable(executable) {
				return definition, errors.New("declaration requires an absolute bin/albedo executable")
			}
			definition.Executable = executable
			continue
		}
		wanted, ok := expected[section][key]
		if !ok {
			return definition, errors.New("unsupported unit directive " + identity)
		}
		decoded, err := declarationValue(value)
		if err != nil || decoded != wanted {
			return definition, errors.New("unsupported unit value " + identity)
		}
	}
	for section, values := range expected {
		if !seenSections[section] {
			return definition, errors.New("missing unit section")
		}
		for key := range values {
			if !seen[section+"."+key] {
				return definition, errors.New("missing unit directive " + section + "." + key)
			}
		}
	}
	if definition.Executable == "" || definition.Environment["ALBEDO_HOME"] != s.home {
		return definition, errors.New("missing declaration executable or environment")
	}
	return definition, nil
}

var ErrServiceFileNotOwned = errors.New("service file is not owned by albedo")

func (observation Observation) FileOwnershipError() error {
	if observation.File == DeclaredFile {
		return fmt.Errorf("%w; manage it through its declaration owner, such as Home Manager", ErrServiceFileNotOwned)
	}
	if observation.Problem != "" {
		return fmt.Errorf("%w: %s", ErrServiceFileNotOwned, observation.Problem)
	}
	return ErrServiceFileNotOwned
}

// CheckFileOwnership is read-only and runs before launcher.lock can be created.
// Only absent files and this CLI's exact regular generated files permit installation.
func (s DaemonUnit) CheckFileOwnership() error {
	if other, exists := s.companion(); exists {
		if _, err := os.Lstat(other.path); err == nil || !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("%w: another daemon service file exists at %s; inspect with albedo daemon status", ErrServiceFileNotOwned, other.path)
		}
	}
	info, err := os.Lstat(s.path)
	if errors.Is(err, os.ErrNotExist) {
		if s.declarative {
			return (Observation{File: DeclaredFile}).FileOwnershipError()
		}
		return nil
	}
	if err != nil {
		return fmt.Errorf("%w: %w", ErrServiceFileNotOwned, err)
	}
	snapshot, err := readDeclarationSnapshot(s.path)
	if err != nil {
		return fmt.Errorf("%w: %w", ErrServiceFileNotOwned, err)
	}
	var parseErr error
	if strings.HasSuffix(s.path, ".plist") {
		_, parseErr = s.parseLaunchdDefinition(snapshot.data)
	} else {
		_, parseErr = s.parseDefinition(snapshot.data)
	}
	if !s.declarative && info.Mode().IsRegular() && parseErr == nil {
		return nil
	}
	var declarationErr error
	if strings.HasSuffix(s.path, ".plist") {
		_, declarationErr = s.parseLaunchdDeclaration(snapshot.data)
	} else if s.declarative || len(snapshot.links) > 0 {
		_, declarationErr = s.parseDeclaration(snapshot.data)
	} else {
		declarationErr = parseErr
	}
	if declarationErr == nil {
		return (Observation{File: DeclaredFile}).FileOwnershipError()
	}
	if parseErr != nil {
		return fmt.Errorf("%w: %w", ErrServiceFileNotOwned, parseErr)
	}
	return fmt.Errorf("%w: generated service file is a symlink", ErrServiceFileNotOwned)
}

// Same reports whether two observations saw the same declaration, including inodes.
func (snapshot *DeclarationSnapshot) Same(other *DeclarationSnapshot) bool {
	return sameDeclarationIdentity(snapshot, other) && bytes.Equal(snapshot.data, other.data)
}
