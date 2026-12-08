// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package api

import (
	"errors"
	"slices"
	"strings"
	"testing"
)

const goodScan = `{"success":true,"message":"Scan retrieved successfully","data":{"scan":{` +
	`"id":4,"project_id":7,"status":"partial","status_reason":null,"total_resources":12,"drifted_count":3,` +
	`"records_new":1,"records_resolved":2,"types_total":5,"types_checked":3,"types_failed":1,"types_unsupported":1,` +
	`"data_sources_skipped":0,"failed_types":{"types":["aws_sqs_queue","aws_iam_role"],"reasons":{"aws_sqs_queue":["throttled"]}},` +
	`"unsupported_types":{"types":["random_id"],"truncated":true},"duration_ms":1500,` +
	`"started_at":"2026-12-04T10:00:00Z","finished_at":"2026-12-04T10:00:02+01:00","a_field_added_later":{"x":[1]}}}}`

func TestDecodeScan_ReadsTheRecord(t *testing.T) {
	scan, err := DecodeScan([]byte(goodScan), 7, 4)
	if err != nil {
		t.Fatal(err)
	}
	c := scan.Coverage
	switch {
	case scan.ID != 4, scan.ProjectID != 7, scan.Status != StatusPartial, scan.StatusReason != "",
		scan.TotalResources != 12, scan.DriftedCount != 3, *scan.RecordsNew != 1, *scan.RecordsResolved != 2,
		c == nil, c.TypesTotal != 5, c.TypesChecked != 3, *c.TypesFailed != 1, *c.TypesUnsupported != 1, *c.DataSourcesSkipped != 0,
		len(scan.FailedTypes) != 2, scan.FailedTypes[0].Type != "aws_sqs_queue", scan.FailedTypes[0].Reasons[0] != "throttled",
		scan.FailedTypes[1].Type != "aws_iam_role", scan.FailedTypes[1].Reasons != nil,
		len(scan.UnsupportedTypes) != 1, !scan.UnsupportedTruncated, *scan.DurationMS != 1500,
		scan.FinishedAt.Sub(*scan.StartedAt).Seconds() != -3598:
		t.Errorf("decoded %+v, coverage %+v", scan, c)
	}
}

func TestDecodeScan_NullCoverage(t *testing.T) {
	body := `{"success":true,"data":{"scan":{"id":4,"project_id":7,"status":"failed","status_reason":"interrupted",` +
		`"total_resources":0,"drifted_count":0,"types_total":null,"types_checked":null,"unsupported_types":null}}}`
	scan, err := DecodeScan([]byte(body), 7, 4)
	if err != nil || scan.Coverage != nil || scan.UnsupportedTypes != nil || scan.StatusReason != ReasonInterrupted {
		t.Errorf("decoded %+v, %v", scan, err)
	}
}

func TestDecodeScan_Warnings(t *testing.T) {
	record := func(field string) string {
		return `{"success":true,"data":{"scan":{"id":4,"project_id":7,"status":"queued",` +
			`"total_resources":0,"drifted_count":0` + field + `}}}`
	}
	tests := []struct {
		name  string
		field string
		want  []string
	}{
		{"absent, as an older server sends it", "", nil},
		{"null", `,"warnings":null`, nil},
		{"empty", `,"warnings":[]`, nil},
		{"codes, known or not", `,"warnings":["state_lineage_changed","added_later"]`, []string{"state_lineage_changed", "added_later"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			scan, err := DecodeScan([]byte(record(tt.field)), 7, 4)
			if err != nil || !slices.Equal(scan.Warnings, tt.want) {
				t.Errorf("warnings %q, error %v; want %q", scan.Warnings, err, tt.want)
			}
		})
	}
	for name, field := range map[string]string{"a string": `,"warnings":"x"`, "of numbers": `,"warnings":[1]`} {
		t.Run(name, func(t *testing.T) {
			if _, err := DecodeScan([]byte(record(field)), 7, 4); !errors.Is(err, ErrMalformed) {
				t.Errorf("error %v, want ErrMalformed", err)
			}
		})
	}
}

// Every one of these must be an error: read leniently, each could pass for a
// scan that found no drift.
func TestDecodeScan_RefusesWhatCannotBeTrusted(t *testing.T) {
	replace := func(old, new string) string { return strings.Replace(goodScan, old, new, 1) }
	tests := map[string]string{
		"not JSON":                    "<html>",
		"empty":                       "",
		"trailing data":               goodScan + "{}",
		"success false":               replace(`"success":true`, `"success":false`),
		"success missing":             replace(`"success":true,`, ``),
		"success a string":            replace(`"success":true`, `"success":"true"`),
		"no data":                     `{"success":true}`,
		"null data":                   `{"success":true,"data":null}`,
		"data an array":               `{"success":true,"data":[]}`,
		"no scan":                     `{"success":true,"data":{}}`,
		"null scan":                   `{"success":true,"data":{"scan":null}}`,
		"drifted_count missing":       replace(`"drifted_count":3,`, ``),
		"drifted_count null":          replace(`"drifted_count":3`, `"drifted_count":null`),
		"drifted_count a string":      replace(`"drifted_count":3`, `"drifted_count":"3"`),
		"drifted_count a float":       replace(`"drifted_count":3`, `"drifted_count":3.5`),
		"drifted_count negative":      replace(`"drifted_count":3`, `"drifted_count":-1`),
		"total_resources missing":     replace(`"total_resources":12,`, ``),
		"status missing":              replace(`"status":"partial",`, ``),
		"status unknown":              replace(`"status":"partial"`, `"status":"done"`),
		"status a number":             replace(`"status":"partial"`, `"status":1`),
		"id missing":                  replace(`"id":4,`, ``),
		"id zero":                     replace(`"id":4`, `"id":0`),
		"id negative":                 replace(`"id":4`, `"id":-4`),
		"another scan":                replace(`"id":4`, `"id":5`),
		"another project":             replace(`"project_id":7`, `"project_id":8`),
		"project_id missing":          replace(`"project_id":7,`, ``),
		"project_id zero":             replace(`"project_id":7`, `"project_id":0`),
		"failed_types wrong shape":    replace(`"failed_types":{"types":["aws_sqs_queue","aws_iam_role"]`, `"failed_types":{"types":"aws_sqs_queue"`),
		"types_checked a string":      replace(`"types_checked":3`, `"types_checked":"3"`),
		"unsupported_types an array":  replace(`"unsupported_types":{"types":["random_id"],"truncated":true}`, `"unsupported_types":["random_id"]`),
		"started_at not a time":       replace(`"started_at":"2026-12-04T10:00:00Z"`, `"started_at":"yesterday"`),
		"status_reason a number":      replace(`"status_reason":null`, `"status_reason":3`),
		"records_new a string":        replace(`"records_new":1`, `"records_new":"1"`),
		"truncated a string":          replace(`"truncated":true`, `"truncated":"yes"`),
		"duration_ms a string":        replace(`"duration_ms":1500`, `"duration_ms":"1500"`),
		"data_sources_skipped object": replace(`"data_sources_skipped":0`, `"data_sources_skipped":{}`),
	}
	for name, body := range tests {
		t.Run(name, func(t *testing.T) {
			if body == goodScan {
				t.Fatal("the replacement did not apply")
			}
			if _, err := DecodeScan([]byte(body), 7, 4); !errors.Is(err, ErrMalformed) {
				t.Errorf("error %v, want ErrMalformed", err)
			}
		})
	}
}

func TestDecodeScan_AnyScanOfTheProjectWhenNoIDIsAsked(t *testing.T) {
	if _, err := DecodeScan([]byte(goodScan), 7, 0); err != nil {
		t.Error(err)
	}
	// With no id asked (the upload's answer), only the record's own check
	// refuses id 0.
	zero := strings.Replace(goodScan, `"id":4`, `"id":0`, 1)
	if _, err := DecodeScan([]byte(zero), 7, 0); !errors.Is(err, ErrMalformed) {
		t.Errorf("scan id 0: error %v, want ErrMalformed", err)
	}
	// The CLI never asks for project 0, so there the comparison with the
	// asked project refuses a project_id of 0 too; this pins the record's own
	// check for a caller that would.
	noProject := strings.Replace(goodScan, `"project_id":7`, `"project_id":0`, 1)
	if _, err := DecodeScan([]byte(noProject), 0, 4); !errors.Is(err, ErrMalformed) {
		t.Errorf("project_id 0: error %v, want ErrMalformed", err)
	}
}

func TestErrorMessage(t *testing.T) {
	if got := ErrorMessage([]byte(`{"success":false,"error":"Project not found"}`)); got != "Project not found" {
		t.Errorf("got %q", got)
	}
	if got := ErrorMessage([]byte(`<html>`)); got != "" {
		t.Errorf("got %q for a body that is not JSON", got)
	}
}
