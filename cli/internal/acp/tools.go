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
	seen := map[string]bool{}
	addLocation := func(path string) {
		if path != "" && !seen[path] {
			update.Locations = append(update.Locations, sdk.ToolCallLocation{Path: path})
			seen[path] = true
		}
	}
	evidence := map[string]bool{}
	if trace := event.ToolTrace; trace != nil {
		for _, activity := range trace.Activities {
			evidence[activity.Kind] = true
			if activity.Kind == "read" {
				addLocation(activity.Target)
			}
		}
		for _, change := range trace.Changes {
			evidence["edit"] = true
			addLocation(change.Path)
			if change.Kind == "diff" && change.NewText != nil {
				update.Content = append(update.Content, diffBlock{Type: "diff", Path: change.Path, OldText: change.OldText, NewText: *change.NewText})
				continue
			}
			reason := change.Reason
			if reason == "" {
				reason = "file snapshots unavailable"
			}
			text := change.Path + ": " + reason
			if change.Diff != "" {
				text += "\nUnified diff:\n" + change.Diff
			}
			update.Content = append(update.Content, wrappedText(text))
		}
	}
	if len(evidence) == 1 {
		for kind := range evidence {
			if mapped, ok := evidenceKinds[kind]; ok {
				update.ToolKind = mapped
			}
		}
	}
	if encoded, err := json.Marshal(update); err == nil && len(encoded) <= toolDisplayLimit {
		return update
	}
	return shortened(update)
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
