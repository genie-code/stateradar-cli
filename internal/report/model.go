// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import "time"

// Report is what one run of stateradar scan found. It is this CLI's own
// shape, the --format json document, so the output stays stable whatever
// fields the server adds.
type Report struct {
	Scan Scan `json:"scan"`
	// Waited says whether the run waited for the scan to end (--wait).
	Waited bool `json:"waited"`
	// Findings is nil when no findings were read: without --wait, for a scan
	// that ended failed or cancelled, and when reading them failed
	// (FindingsError says why).
	Findings *Findings `json:"findings"`
	// FindingsError says why the findings could not be read, when they could
	// not.
	FindingsError string `json:"findings_error,omitempty"`
	// ExitCode is the run's exit status, and Outcome its name.
	ExitCode int    `json:"exit_code"`
	Outcome  string `json:"outcome"`
}

// Scan is the scan record as the report shows it.
type Scan struct {
	ID           uint64  `json:"id"`
	ProjectID    uint64  `json:"project_id"`
	Status       string  `json:"status"`
	StatusReason *string `json:"status_reason"`
	// Warnings are the server's warning codes, all of them, empty when there
	// is none. They change neither the outcome nor the exit code.
	Warnings        []string     `json:"warnings"`
	TotalResources  int          `json:"total_resources"`
	DriftedCount    int          `json:"drifted_count"`
	RecordsNew      *int         `json:"records_new"`
	RecordsResolved *int         `json:"records_resolved"`
	Coverage        *Coverage    `json:"coverage"`
	FailedTypes     []FailedType `json:"failed_types"`
	// UnsupportedTypes is nil when the record names none.
	UnsupportedTypes *UnsupportedTypes `json:"unsupported_types"`
	DurationMS       *int64            `json:"duration_ms"`
	StartedAt        *time.Time        `json:"started_at"`
	FinishedAt       *time.Time        `json:"finished_at"`
}

// Coverage is how many of the upload's resource types the scan compared;
// nil in Scan when the record holds none.
type Coverage struct {
	TypesTotal         int  `json:"types_total"`
	TypesChecked       int  `json:"types_checked"`
	TypesFailed        *int `json:"types_failed"`
	TypesUnsupported   *int `json:"types_unsupported"`
	DataSourcesSkipped *int `json:"data_sources_skipped"`
}

// FailedType is a resource type that was not fully checked.
type FailedType struct {
	Type    string   `json:"type"`
	Reasons []string `json:"reasons"`
}

// UnsupportedTypes names resource types no detector covers.
type UnsupportedTypes struct {
	Types     []string `json:"types"`
	Truncated bool     `json:"truncated"`
}

// Findings are the project's detected drift records (status detected, not
// acknowledged or resolved), from this scan and earlier ones alike, as far as
// they were read.
type Findings struct {
	// Total is how many detected records the project has; Records holds
	// those read, so Total minus len(Records) were not shown.
	Total   int       `json:"total"`
	Records []Finding `json:"records"`
}

// Finding is one detected drift record.
type Finding struct {
	ID           uint64     `json:"id"`
	ResourceType string     `json:"resource_type"`
	ResourceName string     `json:"resource_name"`
	ResourceID   *string    `json:"resource_id"`
	Region       *string    `json:"region"`
	DriftType    string     `json:"drift_type"`
	Severity     string     `json:"severity"`
	Changes      []Change   `json:"changes"`
	DetectedAt   *time.Time `json:"detected_at"`
	LastSeenAt   *time.Time `json:"last_seen_at"`
}

// Change is one changed field with its value in the uploaded state
// (Expected) and live (Actual), as the server gave them ([redacted] when it
// does not disclose a value). A side is nil when the server gave none.
type Change struct {
	Field      string  `json:"field"`
	ChangeType string  `json:"change_type"`
	Expected   *string `json:"expected"`
	Actual     *string `json:"actual"`
}
