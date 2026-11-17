package main

import (
	"strings"
	"testing"
)

// A wire client can call HEAD just like GET. Its declared recovery policy
// and audience reference must both follow it into the generated outputs.
func TestHeadOperationMetadata(t *testing.T) {
	operation := map[string]any{"operationId": "probe", "x-albedo-audience": "client", "x-albedo-recovery": "safe-read"}
	outputs, err := contractMetadata(map[string]any{"paths": map[string]any{"/probe": map[string]any{"head": operation}}})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(outputs["docs/api-client.gen.md"], "HEAD /probe") || !strings.Contains(outputs["cli/internal/daemon/protocol/recovery.gen.go"], "case \"probe\":") {
		t.Fatal("HEAD /probe missing from generated metadata")
	}
}
