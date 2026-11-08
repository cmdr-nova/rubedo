package loginservice

import (
	"path/filepath"
	"strings"
	"unicode"
)

func declarationExecutable(executable string) bool {
	return filepath.IsAbs(executable) && filepath.Base(executable) == "albedo" && filepath.Base(filepath.Dir(executable)) == "bin" && !strings.ContainsFunc(executable, unicode.IsControl)
}
