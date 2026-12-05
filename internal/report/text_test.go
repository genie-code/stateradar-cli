// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import (
	"encoding/json"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/genie-code/stateradar-cli/internal/api"
)

func ptr[T any](v T) *T { return &v }

func waitedReport(findings ...Finding) Report {
	return Report{
		Scan: Scan{
			ID: 4, ProjectID: 7, Status: "completed", TotalResources: 3, DriftedCount: 1,
			Coverage:    &Coverage{TypesTotal: 2, TypesChecked: 2},
			FailedTypes: []FailedType{},
		},
		Waited:   true,
		Findings: &Findings{Total: len(findings), Records: findings},
		ExitCode: 0, Outcome: "completed",
	}
}

func TestWriteText_ValuesAreCutAndChangesBounded(t *testing.T) {
	long := strings.Repeat("v", 100)
	changes := make([]Change, 25)
	for i := range changes {
		changes[i] = Change{Field: "tags.k", Expected: ptr(long), Actual: ptr("")}
	}
	changes[0] = Change{Field: "existence", Expected: nil, Actual: ptr("present")}
	var out strings.Builder
	if err := WriteText(&out, waitedReport(Finding{ResourceType: "aws_iam_role", ResourceName: "ci", Severity: "high", DriftType: "added", Changes: changes})); err != nil {
		t.Fatal(err)
	}
	text := out.String()
	for _, want := range []string{
		"  aws_iam_role ci: added\n",
		"    existence: (none) -> present\n",
		"    tags.k: " + strings.Repeat("v", 80) + `... -> ""` + "\n",
		"    and 5 more fields\n",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("text lacks %q:\n%s", want, text)
		}
	}
	if strings.Contains(text, strings.Repeat("v", 81)) {
		t.Error("a value longer than 80 characters is shown whole")
	}
}

func TestWriteText_UnsupportedTypesAreListedUpToTen(t *testing.T) {
	names := make([]string, 12)
	for i := range names {
		names[i] = "type_" + string(rune('a'+i))
	}
	r := waitedReport()
	r.Scan.Coverage.TypesUnsupported = ptr(40)
	r.Scan.UnsupportedTypes = &UnsupportedTypes{Types: names, Truncated: true}
	var out strings.Builder
	if err := WriteText(&out, r); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "unsupported types: 40 (type_a, type_b, type_c, type_d, type_e, type_f, type_g, type_h, type_i, type_j, and 2 more); the server listed only some of their names\n") {
		t.Errorf("text:\n%s", out.String())
	}

	r.Scan.UnsupportedTypes.Truncated = false
	out.Reset()
	if err := WriteText(&out, r); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "and 2 more)\n") {
		t.Errorf("an untruncated list is said to be truncated:\n%s", out.String())
	}
}

func TestWriteText_SeverityOrder(t *testing.T) {
	r := waitedReport(
		Finding{ResourceName: "l", Severity: "low"},
		Finding{ResourceName: "x", Severity: "extreme"},
		Finding{ResourceName: "c", Severity: "critical"},
		Finding{ResourceName: "m", Severity: "medium"},
		Finding{ResourceName: "h", Severity: "high"},
	)
	var out strings.Builder
	if err := WriteText(&out, r); err != nil {
		t.Fatal(err)
	}
	text := out.String()
	last := -1
	for _, heading := range []string{"critical (1)", "high (1)", "medium (1)", "low (1)", "extreme (1)"} {
		at := strings.Index(text, heading)
		if at <= last {
			t.Fatalf("%q out of order:\n%s", heading, text)
		}
		last = at
	}
}

func TestFromDrift_PairsTheTwoSides(t *testing.T) {
	findings := FromDrift([]api.DriftRecord{{
		ID:       1,
		Expected: []api.FieldValue{{Field: "a", Value: "1"}, {Field: "b", Value: "2"}, {Field: "c", Value: "3"}},
		Actual:   []api.FieldValue{{Field: "a", Value: "9"}, {Field: "x", Value: "8"}},
	}}, 1)
	var got []string
	for _, c := range findings.Records[0].Changes {
		got = append(got, c.Field+"="+deref(c.Expected)+">"+deref(c.Actual))
	}
	want := "a=1>9 b=2>nil x=nil>8 c=3>nil"
	if strings.Join(got, " ") != want {
		t.Errorf("changes %v, want %s", got, want)
	}
}

func deref(s *string) string {
	if s == nil {
		return "nil"
	}
	return *s
}

func TestWriteJSON_IsOneDocumentWithEscapedControls(t *testing.T) {
	// Every class of rune a terminal acts on, and runes just outside them.
	name := "a\x1b[2Jb\x1f c\x7f d\u0080\u009b\u009f\u00a0e \u061c\u200e\u202e\u2066\u2069f \u2028 日本"
	value := "v\u0085\u202ex"
	r := waitedReport(Finding{ResourceName: name, Severity: "high", Changes: []Change{{Field: "f", Expected: &value}}})
	var out strings.Builder
	if err := WriteJSON(&out, r); err != nil {
		t.Fatal(err)
	}
	doc := out.String()
	for _, raw := range []rune{0x1b, 0x1f, 0x7f, 0x80, 0x85, 0x9b, 0x9f, 0x61c, 0x200e, 0x202e, 0x2066, 0x2069, 0x2028} {
		if strings.ContainsRune(doc, raw) {
			t.Errorf("JSON holds U+%04X raw:\n%s", raw, doc)
		}
	}
	for _, escaped := range []string{`a\u001b[2Jb\u001f c\u007f d\u0080\u009b\u009f`, `\u202e`, `\u2069f`} {
		if !strings.Contains(doc, escaped) {
			t.Errorf("JSON lacks %s:\n%s", escaped, doc)
		}
	}
	if !strings.Contains(doc, "\u00a0e") || !strings.Contains(doc, "日本") {
		t.Errorf("JSON escapes what it need not:\n%s", doc)
	}

	var back Report
	dec := json.NewDecoder(strings.NewReader(doc))
	if err := dec.Decode(&back); err != nil || dec.More() {
		t.Fatalf("not exactly one JSON document: %v", err)
	}
	if got := back.Findings.Records[0]; got.ResourceName != name || *got.Changes[0].Expected != value {
		t.Errorf("not lossless: %q, %q", got.ResourceName, *got.Changes[0].Expected)
	}
	var keys map[string]any
	if err := json.Unmarshal([]byte(doc), &keys); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"scan", "waited", "findings", "exit_code", "outcome"} {
		if _, ok := keys[key]; !ok {
			t.Errorf("document lacks %q", key)
		}
	}
}

func TestWriteJSON_InvalidUTF8NeverReachesTheOutput(t *testing.T) {
	var out strings.Builder
	if err := WriteJSON(&out, waitedReport(Finding{ResourceName: "a\xffb\xc3", Changes: []Change{}})); err != nil {
		t.Fatal(err)
	}
	if !utf8.ValidString(out.String()) || !strings.Contains(out.String(), "a\ufffdb\ufffd") {
		t.Errorf("JSON:\n%q", out.String())
	}
	if got := string(escapeControls([]byte("x\xffy"))); got != `x\ufffdy` {
		t.Errorf("escapeControls on invalid UTF-8: %q", got)
	}
}

func TestReasonText(t *testing.T) {
	if got := ReasonText("interrupted"); got != "interrupted: the StateRadar instance running the scan stopped before it ended; the state has to be uploaded again" {
		t.Errorf("interrupted: %q", got)
	}
	if got := ReasonText("new_code\x1b"); got != `new_code\x1b (a reason this version of the CLI does not know)` {
		t.Errorf("unknown: %q", got)
	}
}
