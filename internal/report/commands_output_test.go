// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import (
	"encoding/json"
	"strings"
	"testing"
	"unicode"
)

// runnerSees models, widened, what the GitHub Actions runner (actions/runner
// v2.338.2, ActionCommand.TryParseV2 and TryParse) can take for a workflow
// command: each line split at \n and \r as StreamReader.ReadLine does, the
// characters a culture-sensitive comparison may skip removed (format
// characters, and tab, which the guard skips too), then "::" at the start
// after .NET's TrimStart, or "##[" anywhere. It ignores which command name
// follows, so it flags more than the runner runs.
func runnerSees(text string) bool {
	for _, line := range strings.FieldsFunc(text, func(r rune) bool { return r == '\n' || r == '\r' }) {
		visible := strings.Map(func(r rune) rune {
			if r == '\t' || unicode.Is(unicode.Cf, r) {
				return -1
			}
			return r
		}, line)
		if strings.HasPrefix(strings.TrimLeftFunc(visible, dotnetWhiteSpace), "::") || strings.Contains(visible, "##[") {
			return true
		}
	}
	return false
}

// dotnetWhiteSpace is char.IsWhiteSpace as .NET documents it: the
// SpaceSeparator, LineSeparator and ParagraphSeparator categories, U+0009 to
// U+000D and U+0085.
func dotnetWhiteSpace(r rune) bool {
	return unicode.In(r, unicode.Zs, unicode.Zl, unicode.Zp) || (r >= 0x09 && r <= 0x0d) || r == 0x85
}

// commandProbes are the lines a hostile server or state could send, after
// the probe of the review that found the gap, and variants for each way the
// runner finds a command.
var commandProbes = []string{
	"::error title=StateRadar::forged annotation",
	"::add-mask::x",
	"::warning::forged",
	"::notice::forged",
	"\u00a0::group::forged",
	"\u3000::endgroup::",
	"\u2003\u00ad::stop-commands::t",
	":\u200b:debug::forged",
	"##[error]forged",
	"x ##[warning]forged",
	"#\u00ad#[error]forged",
}

// hostileReport puts probe in every string of a report that reaches the
// output.
func hostileReport(probe string) Report {
	value := "v " + probe
	r := waitedReport(Finding{
		ResourceType: probe, ResourceName: probe, ResourceID: &probe, Region: &probe,
		DriftType: probe, Severity: probe,
		Changes: []Change{{Field: probe, ChangeType: probe, Expected: &probe, Actual: &value}},
	})
	r.Scan.Status = probe
	r.Scan.StatusReason = &probe
	r.Scan.FailedTypes = []FailedType{{Type: probe, Reasons: []string{probe, probe}}}
	r.Scan.UnsupportedTypes = &UnsupportedTypes{Types: []string{probe, probe}}
	r.FindingsError = probe
	return r
}

func TestWriteText_ServerStringsCannotBeWorkflowCommands(t *testing.T) {
	for _, probe := range commandProbes {
		var out strings.Builder
		if err := WriteText(&out, hostileReport(probe)); err != nil {
			t.Fatal(err)
		}
		if runnerSees(out.String()) {
			t.Errorf("probe %q: the runner would take a line for a command:\n%s", probe, out.String())
		}
	}

	var out strings.Builder
	if err := WriteText(&out, hostileReport("::error title=StateRadar::forged annotation")); err != nil {
		t.Fatal(err)
	}
	for _, line := range []string{
		`\x3a:error title=StateRadar::forged annotation (1)`,
		`  \x3a:error title=StateRadar::forged annotation ::error title=StateRadar::forged annotation [region ::error`,
		`    \x3a:error title=StateRadar::forged annotation: ::error title=StateRadar::forged annotation -> v ::error`,
		`  \x3a:error title=StateRadar::forged annotation (::error title=StateRadar::forged annotation, ::error`,
	} {
		if !strings.Contains(out.String(), "\n"+line) {
			t.Errorf("no line starts %q:\n%s", line, out.String())
		}
	}
}

func TestWriteText_LegitimateValuesStayAsTheyAre(t *testing.T) {
	values := []string{"::1", "2001:db8::1", "fe80::1%eth0", "a::b", "#[x]", "# #[", "##", "[##]"}
	for _, value := range values {
		r := waitedReport(Finding{ResourceType: "aws_instance", ResourceName: "web", Severity: "high", DriftType: "modified",
			Changes: []Change{{Field: "ipv6_address", Expected: &value, Actual: &value}}})
		var out strings.Builder
		if err := WriteText(&out, r); err != nil {
			t.Fatal(err)
		}
		if want := "\n    ipv6_address: " + value + " -> " + value + "\n"; !strings.Contains(out.String(), want) {
			t.Errorf("%q is not shown as it is:\n%s", value, out.String())
		}
	}
}

func TestWriteJSON_ServerStringsCannotBeWorkflowCommands(t *testing.T) {
	for _, probe := range commandProbes {
		var out strings.Builder
		if err := WriteJSON(&out, hostileReport(probe)); err != nil {
			t.Fatal(err)
		}
		if runnerSees(out.String()) {
			t.Errorf("probe %q: the runner would take a line for a command:\n%s", probe, out.String())
		}
		var back Report
		if err := json.Unmarshal([]byte(out.String()), &back); err != nil {
			t.Fatalf("probe %q: %v\n%s", probe, err, out.String())
		}
		got := back.Findings.Records[0]
		if got.ResourceType != probe || got.Severity != probe || *got.Changes[0].Actual != "v "+probe ||
			back.Scan.FailedTypes[0].Reasons[1] != probe || back.FindingsError != probe {
			t.Errorf("probe %q does not decode as it was: %+v", probe, back)
		}
	}
}
