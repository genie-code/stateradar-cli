// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package api

// Scan statuses, as the StateRadar API reports them. A scan is queued,
// then running, then ends in one of the four terminal statuses, which never
// change again.
const (
	StatusQueued    = "queued"
	StatusRunning   = "running"
	StatusCompleted = "completed"
	StatusPartial   = "partial"
	StatusFailed    = "failed"
	StatusCancelled = "cancelled"
)

// ReasonInterrupted is the status_reason of a scan whose instance stopped
// before it ended; the state has to be uploaded again.
const ReasonInterrupted = "interrupted"

// knownStatus reports whether status is one this CLI knows how to read. An
// unknown one is refused rather than guessed at.
func knownStatus(status string) bool {
	switch status {
	case StatusQueued, StatusRunning, StatusCompleted, StatusPartial, StatusFailed, StatusCancelled:
		return true
	default:
		return false
	}
}

// Terminal reports whether status is one a scan ends in.
func Terminal(status string) bool {
	switch status {
	case StatusCompleted, StatusPartial, StatusFailed, StatusCancelled:
		return true
	default:
		return false
	}
}
