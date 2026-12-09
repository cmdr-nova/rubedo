package localdaemon

import (
	"crypto/sha256"
	"io"
	"os"
	"strings"
)

// SealedBuildDigest returns the lowercase SHA-256 digest of a sealed daemon
// application, or an empty string if its seal is missing or malformed.
func SealedBuildDigest(appDir string) string {
	const hexLength = sha256.Size * 2
	file, err := os.DirFS(appDir).Open(".build-digest-v2")
	if err != nil {
		return ""
	}
	defer func() { _ = file.Close() }()
	data, err := io.ReadAll(io.LimitReader(file, hexLength+2))
	if err != nil || len(data) != hexLength+1 || data[hexLength] != '\n' {
		return ""
	}
	digest := string(data[:hexLength])
	if strings.Trim(digest, "0123456789abcdef") != "" {
		return ""
	}
	return digest
}
