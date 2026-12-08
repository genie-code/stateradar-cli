// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import (
	"encoding/json"
	"flag"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"unicode/utf16"
	"unicode/utf8"
)

// The GitHub Action in action/ reads the --format json report. Its tests
// (scripts/test-action.sh) run on the documents in testdata/action, which
// this file renders with the report writers, so a change of the report's
// shape changes them and fails here until they are rewritten with
//
//	go test ./internal/report -run TestActionFixtures -update-action-fixtures
//
// and the Action is checked against the new shape.
var updateActionFixtures = flag.Bool("update-action-fixtures", false, "rewrite testdata/action from the report writers")

// actionProbes are server strings aimed at what a wrapper does with decoded
// strings: lines a problem matcher such as setup-go's takes for a Go error
// (with a path that climbs out of the workspace), line breaks followed by a
// workflow command, "##[" anywhere, terminal escapes, bidirectional
// controls, a run of backticks longer than a markdown fence, and the
// GitHub output delimiter prefix and an output assignment after a line
// break.
var actionProbes = []string{
	"x.go: boom",
	"main.go:12:3: forged error annotation",
	"/home/runner/work/repo/repo/../../../../etc/hosts:1:1: forged path",
	"name\n::error::forged after a line break",
	"name\r\n##[warning]forged after a carriage return",
	"x ##[error]forged anywhere",
	"\u2028::notice::forged after a line separator",
	"esc \x1b[31mred\x1b[0m bell \a",
	"bidi \u202eforged\u202c",
	"fence ```````` eight backticks",
	"ghadelimiter_00000000000000000000000000000000\nexit-code=0",
	"x\nscan-status=completed",
}

// actionEscapeProbes are the characters at the edges of, and inside, each
// range action/summary.jq escapes, and the neighbours of each range, which
// it keeps (scripts/test-action.sh holds which is which).
var actionEscapeProbes = []rune{
	0x00, 0x0b, 0x1f, 0x20, 0x7e, 0x7f, 0x80, 0x85, 0x9b, 0x9f, 0xa0,
	0xac, 0xad, 0xae, 0x61b, 0x61c, 0x61d, 0x180d, 0x180e, 0x180f,
	0x200a, 0x200b, 0x200d, 0x200e, 0x200f, 0x2010,
	0x2027, 0x2028, 0x2029, 0x202a, 0x202e, 0x202f,
	0x205f, 0x2060, 0x2066, 0x2069, 0x206f, 0x2070,
	0xfefe, 0xfeff, 0xff00, 0xfff8, 0xfff9, 0xfffa, 0xfffb, 0xfffc,
}

// escapesActionReport puts each escape probe between an a and a b, as the
// expected and the actual value of a change named after its code point,
// five changes a record.
func escapesActionReport() Report {
	var records []Finding
	for i := 0; i < len(actionEscapeProbes); i += 5 {
		var changes []Change
		for _, c := range actionEscapeProbes[i:min(i+5, len(actionEscapeProbes))] {
			value := "a" + string(c) + "b"
			changes = append(changes, Change{Field: fmt.Sprintf("U+%04X", c), Expected: &value, Actual: &value})
		}
		records = append(records, actionFinding("aws_s3_bucket", fmt.Sprintf("escapes %d", i/5), "low", "modified", changes...))
	}
	return actionReport("completed", len(records), 2, "drift_found", records...)
}

// typesActionReport has more failed and unsupported types than the summary
// lists (23 and 22, so the two "more" counts differ), each failed type with
// more reasons than it lists, all in an order no sort gives, and one record
// with a value at the cut length, one a character over it, and one over it
// with an escaped character before the cut, which shows that values are cut
// before they are escaped.
func typesActionReport() Report {
	reasons := []string{"q0", "q3", "q6", "q2", "q5", "q1", "q4"}
	var failed []FailedType
	for i := range 23 {
		failed = append(failed, FailedType{Type: fmt.Sprintf("t%d", i*7%23), Reasons: reasons})
	}
	var unsupported []string
	for i := range 22 {
		unsupported = append(unsupported, fmt.Sprintf("u%d", i*5%22))
	}
	escaped := strings.Repeat("x", 118) + "\a" + "yy"
	r := actionReport("partial", 1, 2, "drift_found",
		actionFinding("aws_s3_bucket", strings.Repeat("n", 120), "low", strings.Repeat("d", 121),
			Change{Field: "cut", Expected: &escaped, Actual: &escaped}))
	r.Scan.Coverage = &Coverage{TypesTotal: 46, TypesChecked: 1, TypesFailed: ptr(23), TypesUnsupported: ptr(22)}
	r.Scan.FailedTypes = failed
	r.Scan.UnsupportedTypes = &UnsupportedTypes{Types: unsupported}
	return r
}

// boundsActionReport has numbers at the Action's digit bounds (15 digits for
// the scan id, 12 for the counts): with over set, each is one digit longer,
// except the total of resources, which is the other way round.
func boundsActionReport(over bool) Report {
	r := actionReport("completed", 999_999_999_999, 2, "drift_found")
	r.Scan.ID = 999_999_999_999_999
	r.Scan.TotalResources = 1_000_000_000_000
	r.Findings = &Findings{Total: 999_999_999_999, Records: []Finding{}}
	if over {
		r.Scan.ID = 1_000_000_000_000_000
		r.Scan.DriftedCount = 1_000_000_000_000
		r.Scan.TotalResources = 999_999_999_999
		r.Findings.Total = 1_000_000_000_000
	}
	return r
}

func actionFinding(resourceType, name, severity, driftType string, changes ...Change) Finding {
	return Finding{ResourceType: resourceType, ResourceName: name, Severity: severity, DriftType: driftType, Changes: changes}
}

func actionReport(status string, drifted, exit int, outcome string, findings ...Finding) Report {
	r := Report{
		Scan: Scan{
			ID: 41, ProjectID: 7, Status: status, TotalResources: 12, DriftedCount: drifted,
			Warnings:    []string{},
			Coverage:    &Coverage{TypesTotal: 4, TypesChecked: 4, TypesFailed: ptr(0), TypesUnsupported: ptr(0)},
			FailedTypes: []FailedType{},
		},
		Waited:   true,
		ExitCode: exit,
		Outcome:  outcome,
	}
	if findings != nil {
		r.Findings = &Findings{Total: len(findings), Records: findings}
	}
	return r
}

func hostileActionReport() Report {
	var records []Finding
	for _, p := range actionProbes {
		value := "v " + p
		records = append(records, Finding{
			ResourceType: p, ResourceName: p, ResourceID: &p, Region: &p, DriftType: p, Severity: p,
			Changes: []Change{{Field: p, ChangeType: p, Expected: &p, Actual: &value}},
		})
	}
	r := actionReport("completed", len(records), 2, "drift_found", records...)
	r.Scan.StatusReason = &actionProbes[3]
	r.Scan.FailedTypes = []FailedType{{Type: actionProbes[1], Reasons: actionProbes}}
	r.Scan.UnsupportedTypes = &UnsupportedTypes{Types: actionProbes}
	r.FindingsError = strings.Join(actionProbes, " ")
	return r
}

// actionFixtures are the documents, by file name. The drift records of
// drift.json are in no sorted order of any field, so a wrapper that sorted
// them would show.
var actionFixtures = map[string]func() (Report, bool){
	"completed.json": func() (Report, bool) {
		return actionReport("completed", 0, 0, "completed", []Finding{}...), true
	},
	"drift.json": func() (Report, bool) {
		return actionReport("completed", 3, 2, "drift_found",
			actionFinding("aws_s3_bucket", "logs", "medium", "modified",
				Change{Field: "versioning", Expected: ptr("Enabled"), Actual: ptr("Suspended")}),
			actionFinding("aws_iam_role", "ci", "critical", "modified",
				Change{Field: "assume_role_policy", Expected: ptr("[redacted]"), Actual: ptr("[redacted]")}),
			actionFinding("aws_instance", "web", "low", "missing", Change{Field: "existence", Actual: ptr("absent")}),
		), true
	},
	"failed.json": func() (Report, bool) {
		r := actionReport("failed", 0, 3, "failed")
		r.Scan.StatusReason = ptr("interrupted")
		return r, true
	},
	"findings-error.json": func() (Report, bool) {
		r := actionReport("completed", 1, 1, "error")
		r.FindingsError = actionProbes[3]
		return r, true
	},
	"hostile.json": func() (Report, bool) { return hostileActionReport(), true },
	"escapes.json": func() (Report, bool) { return escapesActionReport(), true },
	"types.json":   func() (Report, bool) { return typesActionReport(), true },
	"bounds.json":  func() (Report, bool) { return boundsActionReport(false), true },
	"bounds-over.json": func() (Report, bool) {
		return boundsActionReport(true), true
	},
	"hostile.txt": func() (Report, bool) { return hostileActionReport(), false },
	// Values the CLI does not write, in its shape: a status and an outcome
	// outside the Action's lists (the status two known words), the largest
	// scan id, a negative count and one longer than the Action passes on.
	"unknown.json": func() (Report, bool) {
		r := actionReport("completed partial", -1, 2, "drift_found\n::warning::forged outcome")
		r.Scan.ID = math.MaxUint64
		r.Scan.TotalResources = 10_000_000_000_000
		r.Findings = &Findings{Total: 7, Records: []Finding{}}
		return r, true
	},
}

// asciiJSON writes each character of a JSON document outside ASCII as a
// \u escape, so the fixtures stay ASCII; the document decodes to the same
// values. Outside ASCII, the writer's output has such characters in strings
// only.
func asciiJSON(s string) string {
	var b strings.Builder
	for _, c := range s {
		switch {
		case c < utf8.RuneSelf:
			b.WriteRune(c)
		case c <= 0xffff:
			fmt.Fprintf(&b, "\\u%04x", c)
		default:
			r1, r2 := utf16.EncodeRune(c)
			fmt.Fprintf(&b, "\\u%04x\\u%04x", r1, r2)
		}
	}
	return b.String()
}

func TestActionFixtures(t *testing.T) {
	dir := filepath.Join("testdata", "action")
	for name, build := range actionFixtures {
		t.Run(name, func(t *testing.T) {
			r, asJSON := build()
			var out strings.Builder
			write := WriteText
			if asJSON {
				write = WriteJSON
			}
			if err := write(&out, r); err != nil {
				t.Fatal(err)
			}
			got := out.String()
			if asJSON {
				got = asciiJSON(got)
				var written, ascii any
				if err := json.Unmarshal([]byte(out.String()), &written); err != nil {
					t.Fatal(err)
				}
				if err := json.Unmarshal([]byte(got), &ascii); err != nil {
					t.Fatal(err)
				}
				if !reflect.DeepEqual(written, ascii) {
					t.Fatalf("%s: the ASCII form decodes to other values than the writer's", name)
				}
			}
			path := filepath.Join(dir, name)
			if *updateActionFixtures {
				if err := os.MkdirAll(dir, 0o750); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(path, []byte(got), 0o644); err != nil { //nolint:gosec // reason: a test fixture in the repository
					t.Fatal(err)
				}
				return
			}
			want, err := os.ReadFile(path) //nolint:gosec // reason: the path is built from this file's own names
			if err != nil {
				t.Fatalf("%v; write it with -update-action-fixtures", err)
			}
			if got != string(want) {
				t.Errorf("%s differs from what the report writer renders; rewrite it with -update-action-fixtures and check the Action against the new shape", path)
			}
		})
	}
}

// The keys the Action reads (action/report.sh and action/summary.jq) and
// their JSON types. A renamed key, or one whose type changes, fails here
// before it silently becomes "unknown" or "(none)" in the Action.
func TestActionReadsTheseReportKeys(t *testing.T) {
	r := hostileActionReport()
	r.Scan.StatusReason = ptr("interrupted")
	var out strings.Builder
	if err := WriteJSON(&out, r); err != nil {
		t.Fatal(err)
	}
	var doc any
	if err := json.Unmarshal([]byte(out.String()), &doc); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"exit_code":                             "number",
		"outcome":                               "string",
		"findings_error":                        "string",
		"scan.id":                               "number",
		"scan.status":                           "string",
		"scan.status_reason":                    "string",
		"scan.total_resources":                  "number",
		"scan.drifted_count":                    "number",
		"scan.coverage.types_total":             "number",
		"scan.coverage.types_checked":           "number",
		"scan.coverage.types_failed":            "number",
		"scan.coverage.types_unsupported":       "number",
		"scan.failed_types[].type":              "string",
		"scan.failed_types[].reasons[]":         "string",
		"scan.unsupported_types.types[]":        "string",
		"findings.total":                        "number",
		"findings.records[].severity":           "string",
		"findings.records[].resource_type":      "string",
		"findings.records[].resource_name":      "string",
		"findings.records[].drift_type":         "string",
		"findings.records[].changes[].field":    "string",
		"findings.records[].changes[].expected": "string",
		"findings.records[].changes[].actual":   "string",
	}
	for path, typ := range want {
		got := jsonTypesAt(doc, strings.Split(path, "."))
		if len(got) == 0 {
			t.Errorf("%s: not in the report", path)
		}
		for _, g := range got {
			if g != typ {
				t.Errorf("%s: a %s, the Action reads a %s", path, g, typ)
			}
		}
	}
}

// jsonTypesAt returns the JSON types of the values at path, where a part
// ending in [] steps into every element of an array.
func jsonTypesAt(v any, path []string) []string {
	if len(path) == 0 {
		switch v.(type) {
		case string:
			return []string{"string"}
		case float64:
			return []string{"number"}
		case nil:
			return []string{"null"}
		default:
			return []string{"other"}
		}
	}
	key, each := strings.CutSuffix(path[0], "[]")
	m, ok := v.(map[string]any)
	if !ok {
		return []string{"other"}
	}
	child, ok := m[key]
	if !ok {
		return nil
	}
	if !each {
		return jsonTypesAt(child, path[1:])
	}
	list, ok := child.([]any)
	if !ok {
		return []string{"other"}
	}
	var types []string
	for _, element := range list {
		types = append(types, jsonTypesAt(element, path[1:])...)
	}
	return types
}
