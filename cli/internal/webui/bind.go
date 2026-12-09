package webui

import (
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
)

func isValidBindURL(parsed *url.URL, raw string) bool {
	if parsed.Scheme != "http" || parsed.User != nil || parsed.Opaque != "" {
		return false
	}
	if parsed.RawQuery != "" || parsed.ForceQuery || strings.Contains(raw, "#") {
		return false
	}
	if parsed.Path != "" && parsed.Path != "/" {
		return false
	}
	return !strings.HasSuffix(parsed.Host, ":")
}

// ParseBindURL accepts an HTTP listener on an IPv4 address or localhost.
// A port is optional. Keep even the default HTTP port if explicitly supplied.
func ParseBindURL(value string) (*url.URL, error) {
	parsed, err := url.Parse(strings.TrimSpace(value))
	if err != nil || !isValidBindURL(parsed, value) {
		return nil, fmt.Errorf("invalid web bind URL %q: use http://IPv4-address[:port] or http://localhost[:port]", value)
	}
	host := strings.ToLower(parsed.Hostname())
	if host == "localhost" {
		host = "127.0.0.1"
	}
	address, err := netip.ParseAddr(host)
	if err != nil || !address.Is4() {
		return nil, fmt.Errorf("invalid web bind URL %q: use an IPv4 address or localhost", value)
	}
	if port := parsed.Port(); port != "" {
		number, err := strconv.ParseUint(port, 10, 16)
		if err != nil {
			return nil, fmt.Errorf("invalid web bind URL %q: port must be between 0 and 65535", value)
		}
		host = net.JoinHostPort(host, strconv.FormatUint(number, 10))
	}
	return &url.URL{Scheme: "http", Host: host}, nil
}
