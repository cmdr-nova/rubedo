package cli

import (
	"slices"
	"testing"
)

// TestProxyServingArgsKeepTheBodyLimit checks that a background start and the
// login service relaunch the proxy with the limit it was given, and with no
// limit flag when none was set.
func TestProxyServingArgsKeepTheBodyLimit(t *testing.T) {
	cases := []struct {
		serving proxyServing
		want    []string
	}{
		{proxyServing{}, nil},
		{proxyServing{quiet: true}, []string{"--quiet"}},
		{proxyServing{maxBody: 1_000_000}, []string{"--max-request-bytes", "1000000"}},
		{proxyServing{quiet: true, maxBody: 5}, []string{"--quiet", "--max-request-bytes", "5"}},
	}
	for _, tc := range cases {
		if got := tc.serving.args(); !slices.Equal(got, tc.want) {
			t.Errorf("%+v args = %q, want %q", tc.serving, got, tc.want)
		}
	}
}
