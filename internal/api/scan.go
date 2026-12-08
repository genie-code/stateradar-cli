// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package api

import (
	"fmt"
	"time"
)

// Scan is a scan record (GET /scans/{id}, and the 202 of POST /drift/scan)
// after its fields were checked. Strings are the server's and untrusted.
type Scan struct {
	ID        uint64
	ProjectID uint64
	Status    string
	// StatusReason is the fixed code of a failed or cancelled scan, "" when
	// the record has none.
	StatusReason string
	// Warnings are the codes of what may be wrong with the uploaded state,
	// none when the server sends none or does not know the field.
	Warnings       []string
	TotalResources int
	DriftedCount   int
	// RecordsNew and RecordsResolved are nil until the scan ended.
	RecordsNew      *int
	RecordsResolved *int
	// Coverage is nil when the record holds none: while the scan is queued
	// or running, and when it ended before its detection ran.
	Coverage *Coverage
	// FailedTypes are the resource types not fully checked, in the server's
	// order, each with its reason codes.
	FailedTypes []FailedType
	// UnsupportedTypes names types with no detector, at most as many as the
	// server lists; UnsupportedTruncated says the list is not all of them.
	UnsupportedTypes     []string
	UnsupportedTruncated bool
	DurationMS           *int64
	StartedAt            *time.Time
	FinishedAt           *time.Time
}

// Coverage is what share of the upload's resource types the scan compared.
type Coverage struct {
	TypesTotal   int
	TypesChecked int
	// The counts below are nil when the server left them out.
	TypesFailed        *int
	TypesUnsupported   *int
	DataSourcesSkipped *int
}

// FailedType is one resource type the scan could not fully check.
type FailedType struct {
	Type    string
	Reasons []string
}

type wireScanDetail struct {
	Scan *wireScan `json:"scan"`
}

// wireScan has pointers wherever presence matters: a missing drifted_count
// must be an error, not a zero that reads as "no drift".
type wireScan struct {
	ID                 *uint64          `json:"id"`
	ProjectID          *uint64          `json:"project_id"`
	Status             *string          `json:"status"`
	StatusReason       *string          `json:"status_reason"`
	Warnings           []string         `json:"warnings"`
	TotalResources     *int             `json:"total_resources"`
	DriftedCount       *int             `json:"drifted_count"`
	RecordsNew         *int             `json:"records_new"`
	RecordsResolved    *int             `json:"records_resolved"`
	TypesTotal         *int             `json:"types_total"`
	TypesChecked       *int             `json:"types_checked"`
	TypesFailed        *int             `json:"types_failed"`
	TypesUnsupported   *int             `json:"types_unsupported"`
	DataSourcesSkipped *int             `json:"data_sources_skipped"`
	FailedTypes        *wireFailedTypes `json:"failed_types"`
	UnsupportedTypes   *wireUnsupported `json:"unsupported_types"`
	DurationMS         *int64           `json:"duration_ms"`
	StartedAt          *time.Time       `json:"started_at"`
	FinishedAt         *time.Time       `json:"finished_at"`
}

type wireFailedTypes struct {
	Types   []string            `json:"types"`
	Reasons map[string][]string `json:"reasons"`
}

type wireUnsupported struct {
	Types     []string `json:"types"`
	Truncated bool     `json:"truncated"`
}

// DecodeScan decodes the {"scan": {...}} data of a scan answer and checks it
// is a scan of projectID, and of scanID when scanID is not 0.
func DecodeScan(body []byte, projectID, scanID uint64) (Scan, error) {
	var detail wireScanDetail
	if err := decodeData(body, &detail); err != nil {
		return Scan{}, err
	}
	if detail.Scan == nil {
		return Scan{}, fmt.Errorf("%w: no scan in the answer", ErrMalformed)
	}
	scan, err := detail.Scan.validate()
	if err != nil {
		return Scan{}, err
	}
	if scan.ProjectID != projectID {
		return Scan{}, fmt.Errorf("%w: the scan is of project %d, not of project %d", ErrMalformed, scan.ProjectID, projectID)
	}
	if scanID != 0 && scan.ID != scanID {
		return Scan{}, fmt.Errorf("%w: asked for scan %d, got scan %d", ErrMalformed, scanID, scan.ID)
	}
	return scan, nil
}

func (w *wireScan) validate() (Scan, error) {
	switch {
	case w.ID == nil || *w.ID == 0:
		return Scan{}, fmt.Errorf("%w: the scan has no id", ErrMalformed)
	case w.ProjectID == nil || *w.ProjectID == 0:
		return Scan{}, fmt.Errorf("%w: the scan has no project_id", ErrMalformed)
	case w.Status == nil:
		return Scan{}, fmt.Errorf("%w: the scan has no status", ErrMalformed)
	case !knownStatus(*w.Status):
		return Scan{}, fmt.Errorf("%w: unknown scan status %q", ErrMalformed, *w.Status)
	}
	if err := w.validateCounts(); err != nil {
		return Scan{}, err
	}
	scan := Scan{
		ID:              *w.ID,
		ProjectID:       *w.ProjectID,
		Status:          *w.Status,
		Warnings:        w.Warnings,
		TotalResources:  *w.TotalResources,
		DriftedCount:    *w.DriftedCount,
		RecordsNew:      w.RecordsNew,
		RecordsResolved: w.RecordsResolved,
		Coverage:        w.coverage(),
		FailedTypes:     w.failedTypes(),
		DurationMS:      w.DurationMS,
		StartedAt:       w.StartedAt,
		FinishedAt:      w.FinishedAt,
	}
	if w.StatusReason != nil {
		scan.StatusReason = *w.StatusReason
	}
	if w.UnsupportedTypes != nil {
		scan.UnsupportedTypes = w.UnsupportedTypes.Types
		scan.UnsupportedTruncated = w.UnsupportedTypes.Truncated
	}
	return scan, nil
}

// validateCounts requires the two counts a verdict reads, never negative.
func (w *wireScan) validateCounts() error {
	if w.TotalResources == nil || w.DriftedCount == nil {
		return fmt.Errorf("%w: the scan has no total_resources or drifted_count", ErrMalformed)
	}
	if *w.TotalResources < 0 || *w.DriftedCount < 0 {
		return fmt.Errorf("%w: the scan has a negative count", ErrMalformed)
	}
	return nil
}

func (w *wireScan) coverage() *Coverage {
	if w.TypesTotal == nil || w.TypesChecked == nil {
		return nil
	}
	return &Coverage{
		TypesTotal:         *w.TypesTotal,
		TypesChecked:       *w.TypesChecked,
		TypesFailed:        w.TypesFailed,
		TypesUnsupported:   w.TypesUnsupported,
		DataSourcesSkipped: w.DataSourcesSkipped,
	}
}

func (w *wireScan) failedTypes() []FailedType {
	if w.FailedTypes == nil {
		return nil
	}
	failed := make([]FailedType, 0, len(w.FailedTypes.Types))
	for _, name := range w.FailedTypes.Types {
		failed = append(failed, FailedType{Type: name, Reasons: w.FailedTypes.Reasons[name]})
	}
	return failed
}
