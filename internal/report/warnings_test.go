// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"github.com/genie-code/stateradar-cli/internal/api"
)

const (
	lineageLine = "state_lineage_changed: the uploaded state's lineage differs from that of the project's last completed or partial scan; check that it is the right state file for this project"
	serialLine  = "state_serial_regressed: the uploaded state has the lineage of the project's last completed or partial scan but a lower serial; it may be an older copy of the state"
)

func TestWarningLines(t *testing.T) {
	unknown := " (a warning this version of the CLI does not know)"
	many := slices.Repeat([]string{"state_serial_regressed"}, maxShownWarnings)
	tests := []struct {
		name  string
		codes []string
		want  []string
	}{
		{"none", nil, []string{}},
		{"known", []string{"state_lineage_changed", "state_serial_regressed"}, []string{lineageLine, serialLine}},
		{"unknown, cleaned", []string{"new_code\x1b\n"}, []string{`new_code\x1b\x0a` + unknown}},
		{"unknown, cut", []string{strings.Repeat("w", maxNameRunes+1)}, []string{strings.Repeat("w", maxNameRunes) + "..." + unknown}},
		{"as many as are shown", many, slices.Repeat([]string{serialLine}, maxShownWarnings)},
		{"more than are shown", append(slices.Clone(many), "a", "b"),
			append(slices.Repeat([]string{serialLine}, maxShownWarnings), "2 more not shown")},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := WarningLines(tt.codes); !slices.Equal(got, tt.want) {
				t.Errorf("got %q, want %q", got, tt.want)
			}
		})
	}
}

func TestWriteText_ShowsWarningsWhetherOrNotTheRunWaited(t *testing.T) {
	for name, waited := range map[string]bool{"waited": true, "not waited": false} {
		t.Run(name, func(t *testing.T) {
			var out strings.Builder
			r := Report{Scan: Scan{ID: 4, ProjectID: 7, Status: "queued", Warnings: []string{"state_lineage_changed"}}, Waited: waited}
			if err := WriteText(&out, r); err != nil {
				t.Fatal(err)
			}
			if want := "scan 4 of project 7: queued\nwarning: " + lineageLine + "\n"; !strings.HasPrefix(out.String(), want) {
				t.Errorf("text does not start with %q:\n%s", want, out.String())
			}
		})
	}
}

func TestFromScan_WarningsAreNeverNull(t *testing.T) {
	encoded, err := json.Marshal(FromScan(api.Scan{}))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(encoded), `"warnings":[]`) {
		t.Errorf("no empty warnings array:\n%s", encoded)
	}
}
