package acp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

const (
	mcpSignInCommand  = "mcp-sign-in"
	mcpSignInPrompt   = "/" + mcpSignInCommand
	mcpSignOutCommand = "mcp-sign-out"
	mcpSignOutPrompt  = "/" + mcpSignOutCommand
	signInTimeout     = 30 * time.Second
)

// localCommand reports whether blocks are one text block running prompt, and
// the argument after it: what follows any whitespace after the command.
func localCommand(blocks []json.RawMessage, prompt string) (string, bool) {
	text, ok := soleText(blocks)
	if !ok {
		return "", false
	}
	rest, found := strings.CutPrefix(text, prompt)
	if !found || (rest != "" && strings.TrimLeftFunc(rest, unicode.IsSpace) == rest) {
		return "", false
	}
	return strings.TrimSpace(rest), true
}

// startAccount answers /mcp-sign-in or /mcp-sign-out without a turn, as
// agent text. Nothing it sends holds a token or secret. It requires s.mu.
func (s *session) startAccount(a *activity) {
	ctx, cancel := context.WithTimeout(s.ctx, signInTimeout)
	a.stop = cancel
	answer, prefix := s.signInAnswer, "acp-mcp-sign-in-"
	if a.kind == signOutActivity {
		answer, prefix = s.signOutAnswer, "acp-mcp-sign-out-"
	}
	go func() {
		defer cancel()
		text := answer(ctx, a.server)
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.ctx.Err() != nil {
			return
		}
		s.runEffects(s.completeAccount(a, chunkOf(updateAgentChunk, requestMessageID(prefix, s.id, a.request.ID), text)))
	}()
}

// signInAnswer starts the sign-in of the editor's HTTP server called name, or
// with no name the only one that needs one, by the session and the server's
// name, so the adapter never sends its URL. It answers with the authorization
// URL, or on failure a sentence of its own: an error's text may carry a URL.
func (s *session) signInAnswer(ctx context.Context, name string) string {
	info, err := s.client.SessionInfo(ctx)
	if err != nil {
		return "albedo could not read this session's MCP servers; try again."
	}
	server, answer := signInTarget(info.EditorMCPServers(), name)
	if server == nil {
		return answer
	}
	started, err := s.client.StartEditorServerSignIn(ctx, server.Name)
	if err != nil {
		return refusedAccount(server.Name, "start the sign-in for", err)
	}
	if started.Failure != "" {
		return fmt.Sprintf("The sign-in to MCP server %q at %s could not start: %s", server.Name, origin(*server), started.Failure)
	}
	return signInLink(*server, started.URL)
}

// signOutAnswer drops the sign-in the editor's server called name uses and
// says which workspace lost it.
func (s *session) signOutAnswer(ctx context.Context, name string) string {
	if name == "" {
		return "Name the MCP server to sign out of: " + mcpSignOutPrompt + " <server>."
	}
	info, err := s.client.SessionInfo(ctx)
	if err != nil {
		return "albedo could not read this session's MCP servers; try again."
	}
	server, answer := signInTarget(info.EditorMCPServers(), name)
	if server == nil {
		return answer
	}
	if err := s.client.SignOutEditorServer(ctx, server.Name); err != nil {
		return refusedAccount(server.Name, "sign out of", err)
	}
	return fmt.Sprintf("Signed out of MCP server %q at %s for workspace %s. Its sessions there need a sign-in again; run %s %s to sign in.", server.Name, origin(*server), server.Auth.Workspace, mcpSignInPrompt, server.Name)
}

// refusedAccount is the sentence for a failed sign-in or sign-out of server:
// one per refusal code, never the error's text.
func refusedAccount(server, action string, err error) string {
	code := ""
	if api, refused := errors.AsType[*daemon.APIError](err); refused {
		code = api.Code
	}
	switch code {
	case "editor_mcp_server_unknown":
		return fmt.Sprintf("MCP server %q is not one this editor supplied.", server)
	case "editor_mcp_server_no_sign_in":
		return fmt.Sprintf("MCP server %q does not sign in through albedo.", server)
	case "overlay_reattach_required":
		return "albedo lost this session's MCP servers in a restart; reopen the session from the editor, then try again."
	case "session_not_found", "not_acp_session":
		return "albedo does not know this session as one the editor attached; reopen it from the editor."
	}
	return fmt.Sprintf("albedo could not %s MCP server %q; try again.", action, server)
}

// signInTarget is the server /mcp-sign-in signs in to: the HTTP server
// `name` names, or with no name the only one that needs a sign-in. Without
// one, it is nil and the answer says why.
func signInTarget(servers []protocol.ACPMCPServerState, name string) (*protocol.ACPMCPServerState, string) {
	if name != "" {
		for i := range servers {
			server := &servers[i]
			switch {
			case server.Name != name:
			case server.Auth == nil || server.Auth.State == "unavailable":
				return nil, fmt.Sprintf("MCP server %q does not sign in through albedo: %s.", name, signsInElsewhere(*server))
			default:
				return server, ""
			}
		}
		return nil, fmt.Sprintf("No MCP server from the editor is named %q in this session.", name)
	}
	var needing []*protocol.ACPMCPServerState
	for i := range servers {
		if auth := servers[i].Auth; auth != nil && auth.State == "needs_sign_in" {
			needing = append(needing, &servers[i])
		}
	}
	switch len(needing) {
	case 0:
		return nil, "No MCP server from the editor needs a sign-in."
	case 1:
		return needing[0], ""
	}
	names := make([]string, 0, len(needing))
	for _, server := range needing {
		names = append(names, fmt.Sprintf("%s (%s)", server.Name, origin(*server)))
	}
	return nil, "These MCP servers from the editor need a sign-in: " + strings.Join(names, ", ") + ". Run /" + mcpSignInCommand + " <server> for one."
}

func signsInElsewhere(server protocol.ACPMCPServerState) string {
	switch {
	case server.Kind == "stdio":
		return "it runs over stdio"
	case server.Auth != nil && server.Auth.Reason != nil:
		return *server.Auth.Reason
	case server.Auth != nil:
		return "albedo does not sign in to it here"
	}
	return "the editor gives its credentials"
}

// signInLink is the answer with the authorization URL, the server's origin,
// the workspace the sign-in is for and, once known, the issuer it signs in at.
func signInLink(server protocol.ACPMCPServerState, url string) string {
	at := ""
	if server.Auth.Issuer != nil {
		at = ", which signs in at " + *server.Auth.Issuer
	}
	return fmt.Sprintf("Open this link to sign in to MCP server %q at %s%s, for workspace %s:\n\n%s\n\nIts tools join the session after your next turn.", server.Name, origin(server), at, server.Auth.Workspace, url)
}

func origin(server protocol.ACPMCPServerState) string {
	if server.Origin == nil {
		return "an unknown origin"
	}
	return *server.Origin
}
