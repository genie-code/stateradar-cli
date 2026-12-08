// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"encoding/json"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"testing"

	"github.com/genie-code/stateradar-cli/internal/redact"
	"github.com/genie-code/stateradar-cli/internal/report"
)

const (
	lineageWarning = "state_lineage_changed: the uploaded state's lineage differs from that of the project's last completed or partial scan; check that it is the right state file for this project"
	serialWarning  = "state_serial_regressed: the uploaded state has the lineage of the project's last completed or partial scan but a lower serial; it may be an older copy of the state"
)

func acceptedWarning(id int, codes ...string) reply {
	return reply{status: http.StatusAccepted, body: scanJSON(id, "queued", map[string]any{"warnings": codes})}
}

// warnedRun is a run whose upload and scan record both carry codes.
func warnedRun(t *testing.T, args []string, status string, drifted int, codes []string) result {
	t.Helper()
	api := newFakeAPI(t)
	api.upload = []reply{acceptedWarning(42, codes...)}
	api.scans = []reply{ok(endedScan(42, status, drifted, map[string]any{"warnings": codes}))}
	api.drift = []reply{ok(driftJSON(0))}
	return api.run(t, runOpts{args: args})
}

func reportOf(t *testing.T, r result) report.Report {
	t.Helper()
	var doc report.Report
	if err := json.Unmarshal([]byte(r.stdout), &doc); err != nil {
		t.Fatalf("stdout is not JSON: %v\n%s", err, r.stdout)
	}
	return doc
}

func TestScan_WarningsAreShownInEveryFormatAndMode(t *testing.T) {
	codes := []string{"state_lineage_changed", "state_serial_regressed", "added_later"}
	lines := []string{lineageWarning, serialWarning, "added_later (a warning this version of the CLI does not know)"}
	for _, format := range []string{"text", "json"} {
		for _, wait := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, wait %v", format, wait), func(t *testing.T) {
				args := []string{"scan", "--format", format}
				if wait {
					args = append(args, "--wait")
				}
				r := warnedRun(t, args, "completed", 0, codes)

				if r.code != ExitOK {
					t.Fatalf("exit %d, want 0; stderr:\n%s", r.code, r.stderr)
				}
				said := "scan 42: queued\n"
				for _, line := range lines {
					said += "warning: scan 42: " + line + "\n"
				}
				if !strings.Contains(r.stderr, said) || strings.Count(r.stderr, "warning: ") != len(lines) {
					t.Errorf("stderr should say each warning once, right after the upload:\n%s", r.stderr)
				}
				if format == "json" {
					if got := reportOf(t, r).Scan.Warnings; !slices.Equal(got, codes) {
						t.Errorf("scan.warnings %q, want %q", got, codes)
					}
					return
				}
				for _, line := range lines {
					if strings.Count(r.stdout, "\nwarning: "+line+"\n") != 1 {
						t.Errorf("stdout should hold %q once:\n%s", line, r.stdout)
					}
				}
			})
		}
	}
}

func TestScan_NoWarningsFromAnOlderServerOrANullField(t *testing.T) {
	for name, fields := range map[string]map[string]any{"field absent": nil, "field null": {"warnings": nil}} {
		for _, format := range []string{"text", "json"} {
			t.Run(name+", "+format, func(t *testing.T) {
				api := newFakeAPI(t)
				api.upload = []reply{{status: http.StatusAccepted, body: scanJSON(1, "queued", fields)}}
				api.scans = []reply{ok(endedScan(1, "completed", 0, fields))}
				api.drift = []reply{ok(driftJSON(0))}

				r := api.run(t, runOpts{args: []string{"scan", "--wait", "--format", format}})

				if r.code != ExitOK || strings.Contains(r.output(), "warning") != (format == "json") {
					t.Errorf("exit %d, output:\n%s", r.code, r.output())
				}
				if format == "json" && (!strings.Contains(r.stdout, `"warnings": []`) || strings.Contains(r.stderr, "warning")) {
					t.Errorf("want an empty array and no warning line:\n%s", r.output())
				}
			})
		}
	}
}

func TestScan_WarningsChangeNeitherExitCodeNorOutcome(t *testing.T) {
	tests := []struct {
		name        string
		status      string
		drifted     int
		gate        bool
		wantCode    int
		wantOutcome string
	}{
		{"clean", "completed", 0, false, ExitOK, outcomeCompleted},
		{"clean under the gate", "completed", 0, true, ExitOK, outcomeCompleted},
		{"drift under the gate", "completed", 3, true, ExitDrift, outcomeDrift},
		{"partial under the gate", "partial", 0, true, ExitIncomplete, outcomeIncomplete},
		{"failed", "failed", 0, true, ExitIncomplete, outcomeFailed},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			args := []string{"scan", "--wait", "--format", "json"}
			if tt.gate {
				args = append(args, "--fail-on-drift")
			}
			r := warnedRun(t, args, tt.status, tt.drifted, []string{"state_lineage_changed", "state_serial_regressed"})
			if doc := reportOf(t, r); r.code != tt.wantCode || doc.ExitCode != tt.wantCode || doc.Outcome != tt.wantOutcome {
				t.Errorf("exit %d, document %d %s; want %d, %s", r.code, doc.ExitCode, doc.Outcome, tt.wantCode, tt.wantOutcome)
			}
		})
	}
}

func TestScan_WarningsShownAreBounded(t *testing.T) {
	codes := make([]string, 0, 13)
	for i := range 13 {
		codes = append(codes, fmt.Sprintf("code_%d", i))
	}

	text := warnedRun(t, []string{"scan", "--wait"}, "completed", 0, codes)
	for name, output := range map[string]string{"stdout": text.stdout, "stderr": text.stderr} {
		if strings.Count(output, "warning: ") != 11 || !strings.Contains(output, "code_9 ") ||
			strings.Contains(output, "code_10") || !strings.Contains(output, "3 more not shown\n") {
			t.Errorf("%s should show 10 warnings and count the rest:\n%s", name, output)
		}
	}

	doc := warnedRun(t, []string{"scan", "--format", "json"}, "completed", 0, codes)
	if got := reportOf(t, doc).Scan.Warnings; !slices.Equal(got, codes) {
		t.Errorf("the JSON report should hold every code, got %q", got)
	}
}

func TestScan_WarningsAreRepeatedForAStateUploadedAgain(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{acceptedWarning(1, "state_serial_regressed"), acceptedWarning(2, "state_serial_regressed")}
	api.scans = []reply{
		ok(endedScan(1, "failed", 0, map[string]any{"status_reason": "interrupted"})),
		ok(endedScan(2, "completed", 0, map[string]any{"warnings": []string{"state_serial_regressed"}})),
	}
	api.drift = []reply{ok(driftJSON(0))}

	r := api.run(t, runOpts{})

	for _, want := range []string{"warning: scan 1: " + serialWarning, "warning: scan 2: " + serialWarning} {
		if strings.Count(r.stderr, want+"\n") != 1 {
			t.Errorf("stderr should say %q once:\n%s", want, r.stderr)
		}
	}
}

// A warning code is server text: it can start no workflow command, drive no
// terminal and carry the token nowhere, also when cutting it would split the
// token.
func TestSecurity_HostileWarningsAreNeutralized(t *testing.T) {
	pad := strings.Repeat("p", 180)
	codes := []string{
		"::error::forged",
		"##[error]forged",
		"evil\x1b[2J\u009b\u202e\r\n::warning::forged\u2028::notice::forged",
		"##" + testToken,
		pad + testToken,
	}
	for _, format := range []string{"text", "json"} {
		for _, args := range [][]string{{"scan", "--format", format}, {"scan", "--wait", "--format", format}} {
			t.Run(strings.Join(args, " "), func(t *testing.T) {
				r := warnedRun(t, args, "completed", 0, codes)

				if r.code != ExitOK || runnerSeesCommand(r.stdout) || runnerSeesCommand(r.stderr) {
					t.Errorf("exit %d, or a line is a workflow command:\n%s\n%s", r.code, r.stdout, r.stderr)
				}
				assertInert(t, r.stdout)
				assertInert(t, r.stderr)
				for _, want := range []string{
					"warning: scan 42: ::error::forged (",
					`warning: scan 42: \x23#[error]forged (`,
					`warning: scan 42: evil\x1b[2J\u009b\u202e\x0d\x0a::warning::forged\u2028::notice::forged (`,
					`warning: scan 42: \x23#` + redact.Placeholder + " (",
					"warning: scan 42: " + pad + redact.Placeholder,
				} {
					if !strings.Contains(r.stderr, want) {
						t.Errorf("stderr lacks %q:\n%s", want, r.stderr)
					}
				}
				if format == "text" {
					if !strings.Contains(r.stdout, `warning: \x23#`+redact.Placeholder+" (") {
						t.Errorf("stdout:\n%s", r.stdout)
					}
					return
				}
				want := slices.Clone(codes)
				want[3], want[4] = "##"+redact.Placeholder, pad+redact.Placeholder
				if got := reportOf(t, r).Scan.Warnings; !slices.Equal(got, want) {
					t.Errorf("scan.warnings %q, want %q", got, want)
				}
			})
		}
	}
}
