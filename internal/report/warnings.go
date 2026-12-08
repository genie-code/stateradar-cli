// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import "fmt"

// warningSentence is the fixed sentence for a warning code the StateRadar API
// reports on a scan.
func warningSentence(code string) (string, bool) {
	switch code {
	case "state_lineage_changed":
		return "the uploaded state's lineage differs from that of the project's last completed or partial scan; check that it is the right state file for this project", true
	case "state_serial_regressed":
		return "the uploaded state has the lineage of the project's last completed or partial scan but a lower serial; it may be an older copy of the state", true
	default:
		return "", false
	}
}

func warningText(code string) string {
	if text, ok := warningSentence(code); ok {
		return code + ": " + text
	}
	return Clean(code, maxNameRunes) + " (a warning this version of the CLI does not know)"
}

// WarningLines describes a scan's warning codes, one line each: the code with
// a fixed sentence for a known one, else the code itself, cleaned. Past
// maxShownWarnings, one last line says how many were left out.
func WarningLines(codes []string) []string {
	shown := min(len(codes), maxShownWarnings)
	lines := make([]string, 0, shown+1)
	for _, code := range codes[:shown] {
		lines = append(lines, warningText(code))
	}
	if hidden := len(codes) - shown; hidden > 0 {
		lines = append(lines, fmt.Sprintf("%d more not shown", hidden))
	}
	return lines
}
