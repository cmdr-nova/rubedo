package cli

import (
	"context"
	"net"
	"os"
	"testing"
	"time"

	"albedo/cli/internal/webui"
)

// The gateway closes every connection when a stop request ends it, so the
// acknowledgement must reach the CLI first. A lost one makes the CLI report a
// failed stop for a gateway that has already gone. The race showed about once
// in 2,000 stops, so the loop runs more than that, each through the
// production wiring: the stop callback cancels the context that closes the
// HTTP server.
func TestAStopRequestIsAcknowledgedBeforeTheGatewayCloses(t *testing.T) {
	const stops = 3000
	for range stops {
		listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		ctx, shutdown := context.WithCancel(t.Context())
		identity := &webui.Identity{Secret: webui.NewGatewaySecret(), PID: os.Getpid(), Stop: shutdown}
		served := make(chan error, 1)
		go func() { served <- serveGateway(ctx, listener, identity) }()
		manifest := webui.Manifest{URL: "http://" + listener.Addr().String(), PID: os.Getpid(), Secret: identity.Secret}
		if err := webui.RequestStop(manifest); err != nil {
			shutdown()
			t.Fatalf("a stop the gateway accepted returned %v", err)
		}
		select {
		case err := <-served:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(10 * time.Second):
			t.Fatal("the gateway did not stop")
		}
	}
}
