#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# The scan step of the action (action.yml), which runs only after the
# install step succeeded. It checks the token and the inputs, checks that
# the binary is still the file the install step verified, runs
#   stateradar scan --wait --format json --timeout T --project ID
#     [--api-url URL] [--fail-on-drift] -- STATE_FILE
# with its standard output going to a report file in a private directory
# under RUNNER_TEMP and its standard error to the log, then reports what it
# can read (action/report.sh) and exits with the CLI's exit code, so 2
# (drift) and 3 (the scan failed) fail the step as README.md says.
#
# Outputs: exit-code and report-file, and those report.sh writes.
#
# Environment: STATERADAR_API_TOKEN (the api-token input), the INPUT_*
# variables action.yml sets, STATERADAR_BINARY and STATERADAR_BINARY_SHA256
# (outputs of the install step), and the runner's RUNNER_TEMP,
# GITHUB_OUTPUT and GITHUB_STEP_SUMMARY.
#
# Written for bash 3.2, the bash of the macOS runner images.
#
# Requires: bash 3.2+, jq, sha256sum or shasum, mktemp, od and tr.
set -euo pipefail
export LC_ALL=C

ACTION_DIR=""

log() {
  printf 'stateradar action: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

check_runner() {
  [[ -n "${RUNNER_TEMP:-}" && "${RUNNER_TEMP}" == /* && -d "${RUNNER_TEMP}" ]] ||
    die "RUNNER_TEMP must name a directory; run this action in a GitHub Actions job"
  case "${RUNNER_TEMP}" in
    *$'\n'* | *$'\r'*) die "RUNNER_TEMP holds a line break" ;;
    *) ;;
  esac
  [[ -n "${GITHUB_OUTPUT:-}" ]] || die "GITHUB_OUTPUT is not set; run this action in a GitHub Actions job"
  [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] || die "GITHUB_STEP_SUMMARY is not set; run this action in a GitHub Actions job"
}

# Another process of the runner's user could replace the binary between the
# steps; this narrows that window to the time between the check and the run.
check_binary() {
  local binary="${STATERADAR_BINARY:-}" want="${STATERADAR_BINARY_SHA256:-}" actual
  [[ "${binary}" == "${RUNNER_TEMP}"/* && -f "${binary}" && ! -L "${binary}" && -x "${binary}" ]] ||
    die "the binary of the install step is missing, so nothing was run"
  [[ "${want}" =~ ^[0-9a-f]{64}$ ]] || die "the install step gave no sha256 of the binary, so nothing was run"
  actual="$(bash "${ACTION_DIR}/sha256.sh" "${binary}")" || die "could not compute the sha256 of the binary"
  [[ "${actual}" == "${want}" ]] || die "the binary changed since the install step verified it, so nothing was run"
}

main() {
  local report_dir report status=0 reported=0
  local -a args
  ACTION_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  check_runner
  [[ -n "${STATERADAR_API_TOKEN:-}" ]] || die "input api-token is empty: pass the project's machine API token from a secret"
  bash "${ACTION_DIR}/inputs.sh" scan
  check_binary

  report_dir="$(mktemp -d "${RUNNER_TEMP}/stateradar-report.XXXXXXXX")" || die "could not make a directory under RUNNER_TEMP"
  chmod 0700 "${report_dir}"
  report="${report_dir}/report.json"

  args=(scan --wait --format json --timeout "${INPUT_TIMEOUT:-}" --project "${INPUT_PROJECT_ID:-}")
  if [[ -n "${INPUT_API_URL:-}" ]]; then
    args+=(--api-url "${INPUT_API_URL}")
  fi
  if [[ "${INPUT_FAIL_ON_DRIFT:-}" == "true" ]]; then
    args+=(--fail-on-drift)
  fi
  args+=(-- "${INPUT_STATE_FILE:-}")
  "${STATERADAR_BINARY}" "${args[@]}" </dev/null >"${report}" || status=$?

  bash "${ACTION_DIR}/set-output.sh" exit-code "${status}" || reported=1
  bash "${ACTION_DIR}/set-output.sh" report-file "${report}" || reported=1
  bash "${ACTION_DIR}/report.sh" "${report}" "${status}" || reported=1
  if [[ "${status}" -ne 0 ]]; then
    exit "${status}"
  fi
  [[ "${reported}" -eq 0 ]] || die "the scan passed, but its outputs or summary could not be written"
}

main "$@"
