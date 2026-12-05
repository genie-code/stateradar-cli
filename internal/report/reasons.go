// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

// reasonSentence is the fixed sentence for a status_reason code the
// StateRadar API reports on a scan.
func reasonSentence(code string) (string, bool) {
	switch code {
	case "interrupted":
		return "the StateRadar instance running the scan stopped before it ended; the state has to be uploaded again", true
	case "access_revoked":
		return "the API token or user that started the scan lost access before it ran", true
	case "project_deleted":
		return "the project was deleted before the scan ran", true
	case "superseded":
		return "a later upload for the project replaced this scan before it ran", true
	case "credentials_unavailable":
		return "the project's cloud credentials could not be resolved; check that they are configured", true
	case "credentials_rejected":
		return "the cloud provider refused the project's credentials", true
	case "provider_unavailable":
		return "the cloud provider client could not be set up", true
	case "detection_failed":
		return "drift detection failed as a whole", true
	case "storage_failed":
		return "the scan's findings could not all be stored", true
	case "internal_error":
		return "StateRadar failed internally", true
	default:
		return "", false
	}
}

// ReasonText describes a status_reason code: the code with a fixed sentence
// for a known one, else the code itself, cleaned.
func ReasonText(code string) string {
	if text, ok := reasonSentence(code); ok {
		return code + ": " + text
	}
	return Clean(code, maxNameRunes) + " (a reason this version of the CLI does not know)"
}
