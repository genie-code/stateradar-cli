// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

const mainUsage = `stateradar uploads Terraform or OpenTofu state to StateRadar for a drift scan.

Usage:
  stateradar scan [flags] [STATEFILE]
  stateradar version
  stateradar help

Run "stateradar scan --help" for the scan command's flags and exit codes.
`

const scanUsage = `Usage: stateradar scan [flags] [STATEFILE]

Uploads a Terraform or OpenTofu state (format version 4, the output of
terraform state pull or tofu state pull, not show -json) for a drift scan of
one project. STATEFILE is a path to a regular file or a pipe; "-", or no
STATEFILE when standard input is not a terminal, reads the state from
standard input. Flags go before STATEFILE. The state is held in memory
only, never written to disk, and never printed.

Flags:
  --project ID          the project to scan (or STATERADAR_PROJECT_ID)
  --api-url URL         the StateRadar deployment (or STATERADAR_API_URL;
                        default https://app.stateradar.io when neither is
                        given). An empty address is an error and does not
                        select the default. The API is under /api/v1 of it.
                        https is required; plain http is accepted only for
                        loopback addresses, such as localhost, 127.0.0.1
                        and ::1, for local development.
  --token-file PATH     read the API token from the first line of PATH, a
                        regular file (otherwise STATERADAR_API_TOKEN). There
                        is no flag that takes the token itself: command
                        lines show up in process lists and shell history.
  --wait                wait for the scan to end and report its result and
                        the project's detected drift records
  --fail-on-drift       exit 2 when the scan found drift (needs --wait)
  --timeout DURATION    budget for the whole run, reading the input, retries
                        and waiting included, such as 90s or 15m (default
                        15m)
  --format text|json    how the result is written to standard output
                        (default text); progress and warnings always go to
                        standard error

Exit codes:
  0  the upload was accepted (without --wait), or the scan ended completed,
     or partial without --fail-on-drift (with a warning), and no drift gate
     tripped
  1  a usage, configuration, network or API error, the token refused included
  2  --fail-on-drift and the scan found drift, whatever its status
  3  the scan ended failed or cancelled, or partial with --fail-on-drift and
     no drift found (an incomplete check cannot certify "no drift")
`
