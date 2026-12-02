package tui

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
	var item jobLine
	rest, ok := strings.CutPrefix(line, "job finished")
	if !ok {
		if rest, item.cell = strings.CutPrefix(line, "cell finished"); !item.cell {
			return item, false
		}
	} else if after, remote := strings.CutPrefix(rest, " on "); remote {
		host, tail, found := strings.Cut(after, " (")
		if !found {
			return item, false
		}
		item.host, rest = strings.TrimSpace(host), " ("+tail
	}
	summary, found := strings.CutPrefix(rest, " (")
	if !found {
		return item, false
	}
	summary, command, found := strings.Cut(summary, "): ")
	if !found {
		return item, false
	}
	var notes []string
	duration := ""
	for part := range strings.SplitSeq(summary, ",") {
		part = strings.TrimSpace(part)
		switch {
		case part == "" || part == "exit_code=0" || part == "status=ok" || part == "unknown duration":
		case strings.HasPrefix(part, "exit_code="):
			item.failed = true
			notes = append(notes, "exit "+strings.TrimPrefix(part, "exit_code="))
		case strings.HasPrefix(part, "status="):
			item.failed = true
			notes = append(notes, strings.TrimPrefix(part, "status="))
		case part == "timed out":
			item.failed = true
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
	item.outcome = strings.Join(notes, " · ")
	fields := strings.Fields(command)
	if !item.cell && len(fields) > 0 && strings.Contains(fields[0], "/") {
		fields[0] = path.Base(fields[0])
	}
	item.command = strings.Join(fields, " ")
	if runes := []rune(item.command); len(runes) > jobCommandCap {
		item.command = string(runes[:jobCommandCap-1]) + "…"
	}
	return item, true
}

// compactJobNote is the one-row summary of a note made only of job and cell
// completion lines. It reports false for any other note.
func compactJobNote(text string) (string, bool) {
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
		item := items[0]
		parts := []string{"job"}
		switch {
		case item.cell:
			parts[0] = "cell"
		case item.host != "":
			parts[0] = "job on " + item.host
		}
		for _, part := range []string{item.command, item.outcome} {
			if part != "" {
				parts = append(parts, part)
			}
		}
		return strings.Join(parts, " · "), true
	}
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
	return label, true
}
