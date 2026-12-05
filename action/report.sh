#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Reports the JSON report of stateradar scan --format json to the workflow:
# step outputs, one log line and the step summary. Every string in the
# report is untrusted: it can come from the server or from the state, and
# once decoded it can hold a line break followed by "::", "##[", escape
# characters and other controls. So:
#   - outputs and the log line hold only what this script mapped itself:
#     the scan status and the outcome through the allow-lists below (any
#     other value becomes "unknown"), and numbers that are digits only;
#   - decoded strings go to the step summary alone, through summary.jq,
#     which escapes them and puts them in a code fence;
#   - nothing is written to GITHUB_ENV or GITHUB_PATH.
# A report that is empty, too large or not one JSON object (as after exit 1
# before a result existed) gives no outputs here and a summary that says so.
#
# Usage: action/report.sh REPORT EXIT_CODE
#
# Written for bash 3.2, the bash of the macOS runner images.
#
# Requires: bash 3.2+, jq 1.6+, wc, od and tr.
set -euo pipefail
export LC_ALL=C

# The CLI's statuses (internal/api/status.go) and outcomes
# (internal/cli/exitcode.go); internal/cli/action_allowlist_test.go fails
# when they and these lists differ.
STATUSES=(queued running completed partial failed cancelled)
OUTCOMES=(accepted completed partial drift_found incomplete failed cancelled error)
readonly MAX_REPORT_BYTES=134217728

# One value a line, each as JSON, so a string cannot span two lines.
readonly EXTRACT='if length == 1 and (.[0] | type) == "object" then .[0] | [.scan.id, .scan.status, .outcome, .scan.drifted_count, .scan.total_resources, .findings.total] | .[] | tojson else error("not one JSON object") end'

ACTION_DIR=""

log() {
  printf 'stateradar action: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# word RAW LIST...: the word RAW (a JSON value) names when it is a string
# that equals an item of LIST, else "unknown".
word() {
  local raw="${1}" item
  shift
  for item in "$@"; do
    if [[ "${raw}" == "\"${item}\"" ]]; then
      printf '%s\n' "${item}"
      return 0
    fi
  done
  printf 'unknown\n'
}

# digits RAW MAX: RAW (a JSON value) when it is a whole number of at most
# MAX digits, else nothing.
digits() {
  local raw="${1}" max="${2}"
  if [[ "${raw}" =~ ^[0-9]+$ && "${#raw}" -le "${max}" ]]; then
    printf '%s\n' "${raw}"
  fi
}

readable() {
  local report="${1}" size
  [[ -f "${report}" && -s "${report}" ]] || return 1
  size="$(wc -c <"${report}")" || return 1
  size="${size//[[:space:]]/}"
  [[ "${size}" =~ ^[0-9]+$ ]] || return 1
  ((size <= MAX_REPORT_BYTES))
}

write_summary() {
  local report="${1}" status="${2}" outcome="${3}" scan_status="${4}" scan_id="${5}" summary
  summary="$(jq -s -r --arg exit "${status}" --arg outcome "${outcome}" --arg status "${scan_status}" \
    --arg scan "${scan_id:-unknown}" -f "${ACTION_DIR}/summary.jq" "${report}")" || die "could not build the step summary"
  printf '%s\n' "${summary}" >>"${GITHUB_STEP_SUMMARY}"
}

unreadable() {
  local status="${1}"
  log "stateradar scan exited ${status} and wrote no report this action could read; its own messages are above"
  printf '### StateRadar drift scan\n\nstateradar scan exited %s and wrote no report this action could read; its messages are in the log of this step.\n' \
    "${status}" >>"${GITHUB_STEP_SUMMARY}"
}

main() {
  [[ "$#" -eq 2 ]] || die "usage: action/report.sh REPORT EXIT_CODE"
  local report="${1}" status="${2}" values raw_id raw_status raw_outcome raw_drifted raw_total raw_findings
  local scan_id scan_status outcome drifted total findings
  ACTION_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [[ "${status}" =~ ^[0-9]{1,3}$ && "${status}" -le 255 ]] || die "report: not an exit code"
  [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] || die "GITHUB_STEP_SUMMARY is not set; run this action in a GitHub Actions job"

  # shellcheck disable=SC2310 # reason: readable is a predicate; its failures are all "not readable"
  if ! readable "${report}"; then
    unreadable "${status}"
    return 0
  fi
  # jq's message would quote the report, which is untrusted, so it is dropped.
  if ! values="$(jq -s -r "${EXTRACT}" "${report}" 2>/dev/null)"; then
    unreadable "${status}"
    return 0
  fi
  {
    IFS= read -r raw_id
    IFS= read -r raw_status
    IFS= read -r raw_outcome
    IFS= read -r raw_drifted
    IFS= read -r raw_total
    IFS= read -r raw_findings
  } <<<"${values}"

  # jq 1.6 holds numbers as doubles, exact up to 2^53 (16 digits), so a
  # longer id could come out as other digits; at most 15 digits are passed on.
  scan_id="$(digits "${raw_id}" 15)"
  scan_status="$(word "${raw_status}" "${STATUSES[@]}")"
  outcome="$(word "${raw_outcome}" "${OUTCOMES[@]}")"
  drifted="$(digits "${raw_drifted}" 12)"
  total="$(digits "${raw_total}" 12)"
  findings="$(digits "${raw_findings}" 12)"

  bash "${ACTION_DIR}/set-output.sh" scan-status "${scan_status}"
  bash "${ACTION_DIR}/set-output.sh" outcome "${outcome}"
  if [[ -n "${scan_id}" ]]; then bash "${ACTION_DIR}/set-output.sh" scan-id "${scan_id}"; fi
  if [[ -n "${drifted}" ]]; then bash "${ACTION_DIR}/set-output.sh" drifted-count "${drifted}"; fi
  if [[ -n "${total}" ]]; then bash "${ACTION_DIR}/set-output.sh" total-resources "${total}"; fi
  if [[ -n "${findings}" ]]; then bash "${ACTION_DIR}/set-output.sh" findings-total "${findings}"; fi

  log "stateradar scan exited ${status}: outcome ${outcome}, scan ${scan_id:-unknown} ${scan_status}, ${drifted:-an unknown number of} drifted of ${total:-an unknown number of} resources; the step summary lists the findings and ${report} holds the whole report"
  write_summary "${report}" "${status}" "${outcome}" "${scan_status}" "${scan_id}"
}

main "$@"
