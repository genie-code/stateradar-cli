// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"testing"
)

// backslash is built from its code, so no editor or tool can turn the
// escapes below into the characters they stand for.
var backslash = string(rune(92))

// escapedToken spells testToken's "S" as a JSON escape: the body holds no
// plain copy of the token, but decodes to it.
var escapedToken = strings.Replace(testToken, "S", backslash+"u0053", 1)

func mustJSON(t *testing.T, v any) string {
	t.Helper()
	encoded, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return string(encoded)
}

// scanObject is a scan record of testProject as a JSON object, with fields
// set, and without the fields named in drop.
func scanObject(t *testing.T, id int, status string, fields map[string]any, drop ...string) string {
	t.Helper()
	record := map[string]any{
		"id": id, "project_id": testProject, "status": status, "total_resources": 4, "drifted_count": 0,
		"records_new": 0, "records_resolved": 0, "types_total": 2, "types_checked": 1, "types_failed": 1,
		"types_unsupported": 0, "data_sources_skipped": 0, "duration_ms": 10,
	}
	for name, value := range fields {
		record[name] = value
	}
	for _, name := range drop {
		delete(record, name)
	}
	return mustJSON(t, record)
}

// withMember appends a member to a JSON object, so a key can occur twice.
func withMember(object, member string) string {
	return strings.TrimSuffix(object, "}") + "," + member + "}"
}

// A key that occurs twice is decoded by merging both copies into one struct.
// A token in the copy a map-based redactor would drop must still be found,
// wherever the display cuts it, in every output.
func TestSecurity_DuplicatedKeysCannotHideTheToken(t *testing.T) {
	type answers struct{ scan, drift string }
	cases := map[string]func(t *testing.T, leaked string) answers{
		"data.scan": func(t *testing.T, leaked string) answers {
			first := scanObject(t, 1, "failed", map[string]any{"status_reason": leaked})
			second := scanObject(t, 1, "failed", nil, "status_reason")
			return answers{scan: `{"success":true,"data":{"scan":` + first + `,"scan":` + second + `}}`}
		},
		"failed_types": func(t *testing.T, leaked string) answers {
			object := scanObject(t, 1, "partial", nil)
			object = withMember(object, `"failed_types":`+mustJSON(t, map[string]any{"types": []string{"aws_x"}, "reasons": map[string]any{"aws_x": []string{leaked}}}))
			object = withMember(object, `"failed_types":{"types":["aws_x"]}`)
			return answers{scan: `{"success":true,"data":{"scan":` + object + `}}`}
		},
		"failed_types.reasons": func(t *testing.T, leaked string) answers {
			reasons := `{"types":["aws_x"],"reasons":` + mustJSON(t, map[string]any{"aws_x": []string{leaked}}) + `,"reasons":{"aws_y":["z"]}}`
			object := withMember(scanObject(t, 1, "partial", nil), `"failed_types":`+reasons)
			return answers{scan: `{"success":true,"data":{"scan":` + object + `}}`}
		},
		"drift record": func(t *testing.T, leaked string) answers {
			first := mustJSON(t, []any{driftRecord(1, "high", map[string]any{"resource_name": leaked})})
			second := `[{"id":1,"status":"detected"}]`
			page := `{"success":true,"data":{"drift_records":` + first + `,"drift_records":` + second + `,"total":1}}`
			return answers{drift: page}
		},
	}
	for name, build := range cases {
		for _, spelling := range []string{"escaped", "plain"} {
			for _, filler := range []int{155, 160, 175, 190, 199} {
				leaked := strings.Repeat("a", filler) + testToken
				a := build(t, leaked)
				if spelling == "escaped" {
					a.scan = strings.ReplaceAll(a.scan, testToken, escapedToken)
					a.drift = strings.ReplaceAll(a.drift, testToken, escapedToken)
					if strings.Contains(a.scan+a.drift, testToken) || !strings.Contains(a.scan+a.drift, escapedToken) {
						t.Fatal("the escaped answer is not escaped")
					}
				}
				for _, format := range []string{"text", "json"} {
					t.Run(name+" "+spelling+" "+strconv.Itoa(filler)+" "+format, func(t *testing.T) {
						api := newFakeAPI(t)
						api.upload = []reply{accepted(1)}
						if a.drift == "" {
							api.scans = []reply{{status: http.StatusOK, body: a.scan}}
						} else {
							api.scans = []reply{ok(endedScan(1, "completed", 1, nil))}
							api.drift = []reply{{status: http.StatusOK, body: a.drift}}
						}
						r := api.run(t, runOpts{args: []string{"scan", "--wait", "--format", format}})
						if r.code == ExitOK && a.drift == "" {
							t.Errorf("exit 0 for a scan that did not complete")
						}
						if part := leakedPart(r.output(), testToken); part != "" {
							t.Errorf("exit %d; the output holds %q of the token:\nstdout:\n%s\nstderr:\n%s", r.code, part, r.stdout, r.stderr)
						}
					})
				}
			}
		}
	}
}
