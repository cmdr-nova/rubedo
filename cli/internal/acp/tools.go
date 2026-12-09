package acp

import (
	"encoding/json"
	"strings"
	"unicode/utf8"

	"albedo/cli/internal/daemon"

	sdk "github.com/coder/acp-go-sdk"
)

const (
	toolDisplayLimit     = 256 * 1024
	toolTruncationMarker = "[albedo: tool output truncated to fit 256 KiB]"
)

func toolDisplay(event daemon.StreamEvent) toolCall {
	title := event.ToolTitle
	if title == "" {
		title = event.ToolName
	}
	update := toolCall{
		Kind:      updateToolStatus,
		ID:        event.ProgressCallID,
		Title:     title,
		Name:      event.ToolName,
		ToolKind:  sdk.ToolKindOther,
		Status:    sdk.ToolCallStatus(event.ToolStatus),
		RawInput:  event.ToolArgs,
		RawOutput: map[string]string{"result": event.ToolResult},
		Content:   []any{wrappedText(event.ToolResult)},
		Locations: []sdk.ToolCallLocation{},
	}
	applyToolTrace(&update, event.ToolTrace)
	if encoded, err := json.Marshal(update); err == nil && len(encoded) <= toolDisplayLimit {
		return update
	}
	return shortened(update)
}

func applyToolTrace(update *toolCall, trace *daemon.ToolTrace) {
	if trace == nil {
		return
	}
	seen := map[string]bool{}
	evidence := map[string]bool{}
	for _, activity := range trace.Activities {
		evidence[activity.Kind] = true
		if activity.Kind == "read" {
			addUniqueLocation(update, seen, activity.Target)
		}
	}
	for _, change := range trace.Changes {
		evidence["edit"] = true
		addUniqueLocation(update, seen, change.Path)
		update.Content = append(update.Content, fileChangeContent(change))
	}
	if kind, ok := singleEvidenceKind(evidence); ok {
		update.ToolKind = kind
	}
}

func addUniqueLocation(update *toolCall, seen map[string]bool, path string) {
	if path == "" || seen[path] {
		return
	}
	update.Locations = append(update.Locations, sdk.ToolCallLocation{Path: path})
	seen[path] = true
}

func fileChangeContent(change daemon.FileChange) any {
	if change.Kind == "diff" && change.NewText != nil {
		return diffBlock{Type: "diff", Path: change.Path, OldText: change.OldText, NewText: *change.NewText}
	}
	reason := change.Reason
	if reason == "" {
		reason = "file snapshots unavailable"
	}
	text := change.Path + ": " + reason
	if change.Diff != "" {
		text += "\nUnified diff:\n" + change.Diff
	}
	return wrappedText(text)
}

func singleEvidenceKind(evidence map[string]bool) (sdk.ToolKind, bool) {
	if len(evidence) != 1 {
		return "", false
	}
	for kind := range evidence {
		mapped, ok := evidenceKinds[kind]
		return mapped, ok
	}
	return "", false
}

func shortened(update toolCall) toolCall {
	if input, err := json.Marshal(update.RawInput); err != nil || len(input) > toolDisplayLimit/4 {
		update.RawInput = nil
	}
	if encoded, err := json.Marshal(update.Locations); err != nil || len(encoded) > toolDisplayLimit/4 {
		update.Locations = nil
	}
	update.Title = boundedText(update.Title, 4096)
	for text := lastResult(update); ; text = boundedText(text, len(text)/2) {
		update.Content = []any{wrappedText(text + "\n" + toolTruncationMarker)}
		update.RawOutput = map[string]string{"result": text}
		if encoded, err := json.Marshal(update); err == nil && len(encoded) <= toolDisplayLimit {
			return update
		}
	}
}

func lastResult(update toolCall) string {
	result, _ := update.RawOutput.(map[string]string)
	return result["result"]
}

func boundedText(text string, limit int) string {
	if len(text) <= limit {
		return text
	}
	text = text[:limit]
	for !utf8.ValidString(text) {
		text = strings.TrimSuffix(text, text[len(text)-1:])
	}
	return text
}
