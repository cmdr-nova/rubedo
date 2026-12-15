package daemon

import (
	"context"
	"io"
	"net/http"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/daemon/protocol"
)

// AgentEnquiry is how far the daemon got asking a profile's agent what it
// offers. State is asking, signing_in, answered, failed or cancelled.
type AgentEnquiry struct {
	State string
	// Message is what to tell the person: where to finish a sign-in, or why
	// the enquiry failed and what to run by hand.
	Message string
	Models  []AgentModel
}

// AgentModel is a model an agent offers, under the name the agent gives it.
type AgentModel struct {
	ID   string
	Name string
}

// Running reports an enquiry the agent has not answered yet.
func (e AgentEnquiry) Running() bool { return e.State == "asking" || e.State == "signing_in" }

// BeginAgentEnquiry asks the agent a profile named name would run with agent
// saved, without saving it. An enquiry already running for that agent is
// joined. The agent may open a browser on the daemon's machine to sign in.
func BeginAgentEnquiry(ctx context.Context, conn *Connection, name, extension string, agent config.Agent) (AgentEnquiry, error) {
	patch := agentPatch(agent)
	var result AgentEnquiry
	err := executeMutation(ctx, conn, operation{Capability: "agent_enquiries", Name: "ask agent", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewBeginAgentEnquiryRequestWithBody(base, name, "application/json", body)
	}, Body: protocol.AgentEnquiryRequest{Extension: &extension, Agent: &patch}, Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		return decodeAgentEnquiry(data, name, &result)
	})
	return result, err
}

// ReadAgentEnquiry reads how far the enquiry of the profile named name is.
func ReadAgentEnquiry(ctx context.Context, conn *Connection, name string) (AgentEnquiry, error) {
	var result AgentEnquiry
	err := executeRead(ctx, conn, operation{Capability: "agent_enquiries", Name: "read agent enquiry", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewGetAgentEnquiryRequest(base, name)
	}, Policy: readRecovery}, func(data []byte) error {
		return decodeAgentEnquiry(data, name, &result)
	})
	return result, err
}

// CancelAgentEnquiry gives a running enquiry up, which ends its agent and a
// sign-in the agent waits for. One that finished stays as it is.
func CancelAgentEnquiry(ctx context.Context, conn *Connection, name string) error {
	return executeMutation(ctx, conn, operation{Capability: "agent_enquiries", Name: "cancel agent enquiry", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewCancelAgentEnquiryRequest(base, name)
	}, Policy: noRecovery}, []int{204}, func([]byte, int) error { return nil })
}

func decodeAgentEnquiry(data []byte, name string, result *AgentEnquiry) error {
	var wire protocol.AgentEnquiry
	if err := decodeRequired(data, &wire); err != nil {
		return err
	}
	if wire.Profile != name {
		return fieldError("enquiry profile")
	}
	*result = AgentEnquiry{State: string(wire.State), Message: value(wire.Message), Models: make([]AgentModel, len(wire.Models))}
	for i, model := range wire.Models {
		result.Models[i] = AgentModel{ID: model.ID, Name: model.Name}
	}
	return nil
}
