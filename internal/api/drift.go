// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package api

import (
	"fmt"
	"time"
)

// DriftStatusDetected is the status of an open drift record nobody has
// acknowledged yet.
const DriftStatusDetected = "detected"

// DriftRecord is one drift record (GET /drift). Every string is the server's
// and untrusted: resource names and values come from live cloud resources.
type DriftRecord struct {
	ID           uint64
	ResourceType string
	ResourceName string
	// ResourceID and Region are nil when the record has none.
	ResourceID *string
	Region     *string
	DriftType  string
	Severity   string
	Status     string
	// Expected and Actual list each changed field, in the same order, with
	// its value on that side as the server gave it ([redacted] for a value
	// the server does not disclose).
	Expected   []FieldValue
	Actual     []FieldValue
	DetectedAt *time.Time
	LastSeenAt *time.Time
}

// FieldValue is one changed field of a drift record on one side.
type FieldValue struct {
	Field      string `json:"field"`
	Value      string `json:"value"`
	ChangeType string `json:"change_type"`
}

// DriftPage is one page of drift records.
type DriftPage struct {
	Records []DriftRecord
	// Total is how many records match the query across all pages.
	Total int
}

type wireDriftPage struct {
	Records *[]wireDriftRecord `json:"drift_records"`
	Total   *int               `json:"total"`
}

type wireDriftRecord struct {
	ID            *uint64      `json:"id"`
	ResourceType  string       `json:"resource_type"`
	ResourceName  string       `json:"resource_name"`
	ResourceID    *string      `json:"resource_id"`
	Region        *string      `json:"region"`
	DriftType     string       `json:"drift_type"`
	Severity      string       `json:"severity"`
	Status        *string      `json:"status"`
	ExpectedState []FieldValue `json:"expected_state"`
	ActualState   []FieldValue `json:"actual_state"`
	DetectedAt    *time.Time   `json:"detected_at"`
	LastSeenAt    *time.Time   `json:"last_seen_at"`
}

// DecodeDriftPage decodes the data of a GET /drift answer.
func DecodeDriftPage(body []byte) (DriftPage, error) {
	var wire wireDriftPage
	if err := decodeData(body, &wire); err != nil {
		return DriftPage{}, err
	}
	if wire.Records == nil || wire.Total == nil || *wire.Total < 0 {
		return DriftPage{}, fmt.Errorf("%w: no drift_records or total", ErrMalformed)
	}
	page := DriftPage{Records: make([]DriftRecord, 0, len(*wire.Records)), Total: *wire.Total}
	for _, record := range *wire.Records {
		if record.ID == nil || *record.ID == 0 || record.Status == nil {
			return DriftPage{}, fmt.Errorf("%w: a drift record has no id or status", ErrMalformed)
		}
		page.Records = append(page.Records, DriftRecord{
			ID:           *record.ID,
			ResourceType: record.ResourceType,
			ResourceName: record.ResourceName,
			ResourceID:   record.ResourceID,
			Region:       record.Region,
			DriftType:    record.DriftType,
			Severity:     record.Severity,
			Status:       *record.Status,
			Expected:     record.ExpectedState,
			Actual:       record.ActualState,
			DetectedAt:   record.DetectedAt,
			LastSeenAt:   record.LastSeenAt,
		})
	}
	return page, nil
}
