// Package jobnote summarizes background job and cell completion notes.
package jobnote

import (
	"fmt"
	"path"
	"regexp"
	"strings"
)

// A background job or cell that finishes posts a note with one display line
// each: "job finished[ on host] (outcome, duration): command" from
// python/albedo_plugins/run.py and remote.py, and "cell finished (status=...,
// ran Ns): summary" from the kernel's cell announcement. The transcript shows
// such a note as one summary row. web/src/lib/job-note.ts reads the same lines,
// and apps/albedo/test/fixtures/job-notes/cases.json holds both to one result.

type jobLine struct {
	cell    bool
	host    string
	outcome string
	command string
	failed  bool
}

const jobCommandCap = 48

var jobDuration = regexp.MustCompile(`^\d+(\.\d+)?s$`)

func parseJobLine(line string) (jobLine, bool) {
	rest, host, isCell, ok := parseJobPrefix(line)
	if !ok {
		return jobLine{}, false
	}
	summary, found := strings.CutPrefix(rest, " (")
	if !found {
		return jobLine{}, false
	}
	summary, command, found := strings.Cut(summary, "): ")
	if !found {
		return jobLine{}, false
	}
	outcome, failed := parseJobSummary(summary)
	return jobLine{
		cell:    isCell,
		host:    host,
		outcome: outcome,
		command: formatJobCommand(command, isCell),
		failed:  failed,
	}, true
}

func parseJobPrefix(line string) (rest, host string, isCell, ok bool) {
	if after, found := strings.CutPrefix(line, "job finished"); found {
		if remoteTail, remote := strings.CutPrefix(after, " on "); remote {
			remoteHost, tail, cut := strings.Cut(remoteTail, " (")
			if !cut {
				return "", "", false, false
			}
			return " (" + tail, strings.TrimSpace(remoteHost), false, true
		}
		return after, "", false, true
	}
	if after, found := strings.CutPrefix(line, "cell finished"); found {
		return after, "", true, true
	}
	return "", "", false, false
}

func parseJobSummary(summary string) (string, bool) {
	var notes []string
	duration := ""
	failed := false
	for part := range strings.SplitSeq(summary, ",") {
		part = strings.TrimSpace(part)
		switch {
		case part == "" || part == "exit_code=0" || part == "status=ok" || part == "unknown duration":
		case strings.HasPrefix(part, "exit_code="):
			failed = true
			notes = append(notes, "exit "+strings.TrimPrefix(part, "exit_code="))
		case strings.HasPrefix(part, "status="):
			failed = true
			notes = append(notes, strings.TrimPrefix(part, "status="))
		case part == "timed out":
			failed = true
			notes = append(notes, part)
		case strings.HasPrefix(part, "ran "):
			duration = strings.TrimPrefix(part, "ran ")
		case jobDuration.MatchString(part):
			duration = part
		default:
			notes = append(notes, part)
		}
	}
	if duration != "" {
		notes = append(notes, duration)
	}
	return strings.Join(notes, " · "), failed
}

func formatJobCommand(command string, isCell bool) string {
	fields := strings.Fields(command)
	if !isCell && len(fields) > 0 && strings.Contains(fields[0], "/") {
		fields[0] = path.Base(fields[0])
	}
	formatted := strings.Join(fields, " ")
	if runes := []rune(formatted); len(runes) > jobCommandCap {
		return string(runes[:jobCommandCap-1]) + "…"
	}
	return formatted
}

// Compact is the one-row summary of a note made only of job and cell
// completion lines. It reports false for any other note.
func Compact(text string) (string, bool) {
	var items []jobLine
	for line := range strings.SplitSeq(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		item, ok := parseJobLine(line)
		if !ok {
			return "", false
		}
		items = append(items, item)
	}
	if len(items) == 0 {
		return "", false
	}
	if len(items) == 1 {
		return formatSingleJobNote(items[0]), true
	}
	return formatMultiJobNote(items), true
}

func formatSingleJobNote(item jobLine) string {
	label := "job"
	switch {
	case item.cell:
		label = "cell"
	case item.host != "":
		label = "job on " + item.host
	}
	parts := []string{label}
	for _, part := range []string{item.command, item.outcome} {
		if part != "" {
			parts = append(parts, part)
		}
	}
	return strings.Join(parts, " · ")
}

func formatMultiJobNote(items []jobLine) string {
	failed, cells := 0, 0
	for _, item := range items {
		if item.failed {
			failed++
		}
		if item.cell {
			cells++
		}
	}
	noun := "jobs and cells"
	switch cells {
	case 0:
		noun = "jobs"
	case len(items):
		noun = "cells"
	}
	label := fmt.Sprintf("%d %s finished", len(items), noun)
	if failed > 0 {
		label += fmt.Sprintf(" (%d failed)", failed)
	}
	if items[0].command != "" {
		label += fmt.Sprintf(" · %s (+%d)", items[0].command, len(items)-1)
	}
	return label
}
