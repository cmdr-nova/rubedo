// albedo web install restarts a running service gateway only when the gateway
// serves differently from the refreshed definition. A missed difference leaves
// the old listener running (a new --port has no effect until a restart); a
// false one restarts a gateway that already serves the request, and fails the
// check that the replacement serves it when port 0 was asked for. The
// comparison is pure, so it is checked here over generated options.
package cli

import (
	"strconv"
	"testing"

	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/webui"

	"pgregory.net/rapid"
)

func TestGatewayDiffersOnTheListeningPort(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		host := rapid.SampledFrom([]string{"", "127.0.0.1", "0.0.0.0"}).Draw(t, "host")
		bindPort := rapid.SampledFrom([]string{"", "0", "4317", "5000"}).Draw(t, "bind port")
		requested := webui.Options{Port: rapid.SampledFrom([]int{0, 4317, 5000, 6000}).Draw(t, "port")}
		if host != "" {
			requested.BindURL = "http://" + host
			if bindPort != "" {
				requested.BindURL += ":" + bindPort
			}
		}
		requested.Local = host == "" && rapid.Bool().Draw(t, "local")
		// A gateway started from the request records the port it bound: the
		// bind URL's port when it has one, else --port, and any free port for 0.
		free := rapid.SampledFrom([]int{4317, 5000, 6000, 41234}).Draw(t, "free port")
		bound := requested.Port
		if host != "" && bindPort != "" {
			bound, _ = strconv.Atoi(bindPort)
		}
		if bound == 0 {
			bound = free
		}
		serving := requested
		serving.Port = bound
		if gatewayDiffers(requested, serving) {
			t.Fatalf("%+v differs from the gateway it starts, %+v", requested, serving)
		}
		// Another port through the flag the request uses must restart it.
		other := rapid.SampledFrom([]int{4317, 5000, 6000}).Filter(func(port int) bool { return port != bound }).Draw(t, "other port")
		moved := requested
		if host != "" && bindPort != "" {
			moved.BindURL = "http://" + host + ":" + strconv.Itoa(other)
		} else {
			moved.Port = other
		}
		if !gatewayDiffers(moved, serving) {
			t.Fatalf("%+v matches a gateway on port %d", moved, bound)
		}
	})
}
