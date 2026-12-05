// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import "github.com/genie-code/stateradar-cli/internal/api"

// Exit codes, as README.md and the help text document them.
const (
	// ExitOK: the upload was accepted (without --wait), or the scan ended
	// with no drift gate tripped.
	ExitOK = 0
	// ExitError: a usage, configuration, network or API error, the token
	// refused included.
	ExitError = 1
	// ExitDrift: --fail-on-drift and the scan found drift.
	ExitDrift = 2
	// ExitIncomplete: the scan ended failed or cancelled, or partial with
	// --fail-on-drift and no drift found.
	ExitIncomplete = 3
)

// Outcome names, the outcome field of the JSON report.
const (
	outcomeAccepted   = "accepted"
	outcomeCompleted  = "completed"
	outcomePartial    = "partial"
	outcomeDrift      = "drift_found"
	outcomeIncomplete = "incomplete"
	outcomeFailed     = "failed"
	outcomeCancelled  = "cancelled"
	outcomeError      = "error"
)

// verdict maps a scan that ended to the run's exit code and outcome. Drift
// found under --fail-on-drift is exit 2 whatever the status, since findings
// were still stored. A partial scan cannot certify "no drift", so under
// --fail-on-drift it is exit 3; without, it is a warning.
func verdict(scan api.Scan, failOnDrift bool) (int, string) {
	if failOnDrift && scan.DriftedCount > 0 {
		return ExitDrift, outcomeDrift
	}
	switch scan.Status {
	case api.StatusCompleted:
		return ExitOK, outcomeCompleted
	case api.StatusPartial:
		if failOnDrift {
			return ExitIncomplete, outcomeIncomplete
		}
		return ExitOK, outcomePartial
	case api.StatusCancelled:
		return ExitIncomplete, outcomeCancelled
	default:
		return ExitIncomplete, outcomeFailed
	}
}
