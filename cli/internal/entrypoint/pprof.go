//go:build pprof

package entrypoint

import (
	"log"
	"net/http"
	"net/http/pprof"
	"os"
	"time"
)

// a pprof build (go build -tags pprof) serves net/http/pprof on
// ALBEDO_PPROF, e.g. 127.0.0.1:6060, for profiling a live TUI.
func init() {
	if addr := os.Getenv("ALBEDO_PPROF"); addr != "" {
		mux := http.NewServeMux()
		mux.HandleFunc("GET /debug/pprof/", pprof.Index)
		mux.HandleFunc("GET /debug/pprof/cmdline", pprof.Cmdline)
		mux.HandleFunc("GET /debug/pprof/profile", pprof.Profile)
		mux.HandleFunc("GET /debug/pprof/symbol", pprof.Symbol)
		mux.HandleFunc("GET /debug/pprof/trace", pprof.Trace)
		server := &http.Server{Addr: addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
		go func() {
			if err := server.ListenAndServe(); err != nil {
				log.Printf("pprof server: %v", err)
			}
		}()
	}
}
