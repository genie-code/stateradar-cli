// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"unicode"

	"github.com/genie-code/stateradar-cli/internal/redact"
	"github.com/genie-code/stateradar-cli/internal/report"
)

// runnerSeesCommand models, widened, what the GitHub Actions runner
// (actions/runner v2.338.2) can take for a workflow command: each line split
// at \n and \r, format characters and tabs removed (a culture-sensitive
// comparison may skip the former, and the guard skips both), then "::" at
// the start after .NET's TrimStart, or "##[" anywhere.
func runnerSeesCommand(text string) bool {
	for _, line := range strings.FieldsFunc(text, func(r rune) bool { return r == '\n' || r == '\r' }) {
		visible := strings.Map(func(r rune) rune {
			if r == '\t' || unicode.Is(unicode.Cf, r) {
				return -1
			}
			return r
		}, line)
		trimmed := strings.TrimLeftFunc(visible, func(r rune) bool {
			return unicode.In(r, unicode.Zs, unicode.Zl, unicode.Zp) || (r >= 0x09 && r <= 0x0d) || r == 0x85
		})
		if strings.HasPrefix(trimmed, "::") || strings.Contains(visible, "##[") {
			return true
		}
	}
	return false
}

// Server strings in every position of the report, some of them starting a
// line, can make no line a workflow command, in either format.
func TestSecurity_ServerStringsCannotBeWorkflowCommands(t *testing.T) {
	const (
		severity = "::error title=StateRadar::forged annotation"
		resType  = "::add-mask::x"
		failed   = "::warning::forged"
		field    = "::notice::forged"
		legacy   = "##[error]forged"
		spaced   = "\u3000::group::forged"
		hidden   = "#\u00ad#[error]r"
		value    = "::error::v"
	)
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(endedScan(1, "partial", 1, map[string]any{
		"status_reason":     legacy,
		"failed_types":      map[string]any{"types": []string{failed}, "reasons": map[string][]string{failed: {legacy}}},
		"unsupported_types": map[string]any{"types": []string{spaced, legacy}, "truncated": false},
	}))}
	api.drift = []reply{ok(driftJSON(1, driftRecord(1, severity, map[string]any{
		"resource_type": resType, "resource_name": legacy, "resource_id": spaced, "region": hidden, "drift_type": legacy,
		"expected_state": []map[string]string{{"field": field, "value": value, "change_type": legacy}},
		"actual_state":   []map[string]string{{"field": field, "value": legacy, "change_type": legacy}},
	})))}

	t.Run("text", func(t *testing.T) {
		r := api.run(t, runOpts{args: []string{"scan", "--wait"}})
		if r.code != ExitOK {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
		if runnerSeesCommand(r.stdout) || runnerSeesCommand(r.stderr) {
			t.Errorf("a line is a workflow command:\n%s\n%s", r.stdout, r.stderr)
		}
		for _, line := range []string{
			`\x3a:error title=StateRadar::forged annotation (1)`,
			`  \x3a:add-mask::x \x23#[error]forged [region \x23` + "\u00ad#[error]r, id \u3000::group::forged]: " + `\x23#[error]forged`,
			`    \x3a:notice::forged: ::error::v -> \x23#[error]forged`,
			`  \x3a:warning::forged (\x23#[error]forged)`,
			`unsupported types: 2 (` + "\u3000::group::forged, " + `\x23#[error]forged)`,
			`reason: \x23#[error]forged (a reason this version of the CLI does not know)`,
		} {
			if !strings.Contains(r.stdout, "\n"+line+"\n") {
				t.Errorf("no line %q:\n%s", line, r.stdout)
			}
		}
	})

	t.Run("json", func(t *testing.T) {
		r := api.run(t, runOpts{args: []string{"scan", "--wait", "--format", "json"}})
		if r.code != ExitOK {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
		if runnerSeesCommand(r.stdout) || runnerSeesCommand(r.stderr) {
			t.Errorf("a line is a workflow command:\n%s\n%s", r.stdout, r.stderr)
		}
		var rep report.Report
		if err := json.Unmarshal([]byte(r.stdout), &rep); err != nil {
			t.Fatalf("%v\n%s", err, r.stdout)
		}
		got := rep.Findings.Records[0]
		for decoded, sent := range map[*string]string{
			&got.Severity: severity, &got.ResourceType: resType, &got.ResourceName: legacy, got.ResourceID: spaced,
			got.Region: hidden, &got.DriftType: legacy, &got.Changes[0].Field: field, got.Changes[0].Expected: value,
			got.Changes[0].Actual: legacy, &got.Changes[0].ChangeType: legacy, rep.Scan.StatusReason: legacy,
			&rep.Scan.FailedTypes[0].Type: failed, &rep.Scan.FailedTypes[0].Reasons[0]: legacy,
			&rep.Scan.UnsupportedTypes.Types[1]: legacy,
		} {
			if *decoded != sent {
				t.Errorf("%q decodes as %q", sent, *decoded)
			}
		}
	})
}

// Server text on standard error, in an error, a status and a progress line.
func TestSecurity_ServerTextOnStandardErrorCannotBeACommand(t *testing.T) {
	for _, format := range []string{"text", "json"} {
		t.Run(format+" error text", func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{{status: http.StatusBadRequest, body: errorBody("##[error]x ::error::y")}}
			r := api.run(t, runOpts{args: []string{"scan", "--format", format}})
			if r.code != ExitError || runnerSeesCommand(r.stderr) || !strings.Contains(r.stderr, `: \x23#[error]x ::error::y`+"\n") {
				t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
			}
		})
		t.Run(format+" status", func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1)}
			api.scans = []reply{ok(scanJSON(1, "##[error]s", nil))}
			r := api.run(t, runOpts{args: []string{"scan", "--wait", "--format", format}})
			if r.code != ExitError || runnerSeesCommand(r.stderr) || !strings.Contains(r.stderr, `"\x23#[error]s"`) {
				t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
			}
		})
		t.Run(format+" progress", func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{
				{status: http.StatusTooManyRequests, header: map[string]string{"Retry-After": "1"}, body: errorBody("##[error]slow")},
				accepted(1),
			}
			r := api.run(t, runOpts{args: []string{"scan", "--format", format}})
			if r.code != ExitOK || runnerSeesCommand(r.stderr) || !strings.Contains(r.stderr, `(\x23#[error]slow)`) {
				t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
			}
		})
	}
}

// A whole line of server text, after redaction, truncation and
// sanitization.
func TestPrinter_LinesCannotBeWorkflowCommands(t *testing.T) {
	tests := []struct{ in, want string }{
		{"::error title=StateRadar::forged annotation (1)", `\x3a:error title=StateRadar::forged annotation (1)`},
		{"  ::add-mask::x", `  \x3a:add-mask::x`},
		{"\u00a0::warning::x", "\u00a0" + `\x3a:warning::x`},
		{"##[error]x and ##[warning]y", `\x23#[error]x and \x23#[warning]y`},
		{"address ::1, 2001:db8::1, fe80::1%eth0", "address ::1, 2001:db8::1, fe80::1%eth0"},
		{"##" + testToken + "]", `\x23#` + redact.Placeholder + "]"},
		{"fe80::1\u2028::1", `fe80::1\u2028::1`},
		{"a\n::error::x", `a\x0a::error::x`},
	}
	for _, tt := range tests {
		var line bytes.Buffer
		errs := &printer{w: &line}
		errs.addSecret(testToken)
		errs.say("%s", tt.in)
		if line.String() != tt.want+"\n" {
			t.Errorf("say(%q) wrote %q, want %q", tt.in, line.String(), tt.want+"\n")
		}
	}
}

// The redaction of the report runs after it was rendered, and its
// placeholder starts with '[', so "##" before a secret would end as "##[".
func TestSecurity_RedactionCannotCompleteACommand(t *testing.T) {
	errs := &printer{w: &bytes.Buffer{}}
	errs.addSecret(testToken)
	name := "x ##" + testToken
	rep := report.Report{
		Scan:     report.Scan{ID: 1, ProjectID: 7, Status: "completed", FailedTypes: []report.FailedType{}},
		Waited:   true,
		Findings: &report.Findings{Total: 1, Records: []report.Finding{{ResourceName: name, Severity: "high", Changes: []report.Change{}}}},
	}
	for _, format := range []string{formatText, formatJSON} {
		var out bytes.Buffer
		if code := writeReport(&out, format, rep, errs); code != ExitOK {
			t.Fatalf("%s: exit %d", format, code)
		}
		if runnerSeesCommand(out.String()) || strings.Contains(out.String(), testToken) {
			t.Errorf("%s:\n%s", format, out.String())
		}
	}

	var text bytes.Buffer
	writeReport(&text, formatText, rep, errs)
	if !strings.Contains(text.String(), `x \x23#`+redact.Placeholder) {
		t.Errorf("text:\n%s", text.String())
	}
	var doc bytes.Buffer
	writeReport(&doc, formatJSON, rep, errs)
	var back report.Report
	if err := json.Unmarshal(doc.Bytes(), &back); err != nil || back.Findings.Records[0].ResourceName != "x ##"+redact.Placeholder {
		t.Errorf("json (%v):\n%s", err, doc.String())
	}
}
