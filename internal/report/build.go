// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import "github.com/genie-code/stateradar-cli/internal/api"

// FromScan is the report's view of a scan record.
func FromScan(scan api.Scan) Scan {
	out := Scan{
		ID:              scan.ID,
		ProjectID:       scan.ProjectID,
		Status:          scan.Status,
		Warnings:        nonNil(scan.Warnings),
		TotalResources:  scan.TotalResources,
		DriftedCount:    scan.DriftedCount,
		RecordsNew:      scan.RecordsNew,
		RecordsResolved: scan.RecordsResolved,
		FailedTypes:     make([]FailedType, 0, len(scan.FailedTypes)),
		DurationMS:      scan.DurationMS,
		StartedAt:       scan.StartedAt,
		FinishedAt:      scan.FinishedAt,
	}
	if scan.StatusReason != "" {
		reason := scan.StatusReason
		out.StatusReason = &reason
	}
	if c := scan.Coverage; c != nil {
		out.Coverage = &Coverage{
			TypesTotal:         c.TypesTotal,
			TypesChecked:       c.TypesChecked,
			TypesFailed:        c.TypesFailed,
			TypesUnsupported:   c.TypesUnsupported,
			DataSourcesSkipped: c.DataSourcesSkipped,
		}
	}
	for _, failed := range scan.FailedTypes {
		out.FailedTypes = append(out.FailedTypes, FailedType{Type: failed.Type, Reasons: nonNil(failed.Reasons)})
	}
	if scan.UnsupportedTypes != nil || scan.UnsupportedTruncated {
		out.UnsupportedTypes = &UnsupportedTypes{Types: nonNil(scan.UnsupportedTypes), Truncated: scan.UnsupportedTruncated}
	}
	return out
}

// FromDrift is the report's view of the detected drift records read, of
// total.
func FromDrift(records []api.DriftRecord, total int) *Findings {
	findings := &Findings{Total: total, Records: make([]Finding, 0, len(records))}
	for _, record := range records {
		findings.Records = append(findings.Records, Finding{
			ID:           record.ID,
			ResourceType: record.ResourceType,
			ResourceName: record.ResourceName,
			ResourceID:   record.ResourceID,
			Region:       record.Region,
			DriftType:    record.DriftType,
			Severity:     record.Severity,
			Changes:      pairChanges(record.Expected, record.Actual),
			DetectedAt:   record.DetectedAt,
			LastSeenAt:   record.LastSeenAt,
		})
	}
	return findings
}

// pairChanges joins the two sides of a record, which the server lists for
// the same fields in the same order. Entries that do not line up are kept
// apart rather than paired with the wrong field.
func pairChanges(expected, actual []api.FieldValue) []Change {
	changes := make([]Change, 0, max(len(expected), len(actual)))
	for i := range max(len(expected), len(actual)) {
		switch {
		case i >= len(expected):
			changes = append(changes, oneSide(actual[i], false))
		case i >= len(actual):
			changes = append(changes, oneSide(expected[i], true))
		case expected[i].Field != actual[i].Field:
			changes = append(changes, oneSide(expected[i], true), oneSide(actual[i], false))
		default:
			exp, act := expected[i].Value, actual[i].Value
			changes = append(changes, Change{Field: expected[i].Field, ChangeType: expected[i].ChangeType, Expected: &exp, Actual: &act})
		}
	}
	return changes
}

func oneSide(entry api.FieldValue, expected bool) Change {
	value := entry.Value
	change := Change{Field: entry.Field, ChangeType: entry.ChangeType}
	if expected {
		change.Expected = &value
	} else {
		change.Actual = &value
	}
	return change
}

func nonNil(list []string) []string {
	if list == nil {
		return []string{}
	}
	return list
}
