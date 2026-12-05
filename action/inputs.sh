#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Checks the action's inputs (action.yml passes them as INPUT_* variables)
# before anything is downloaded or run, so a wrong or missing value stops
# the step instead of turning into an install-only run that looks like a
# passed drift check. Messages name the input, never its value: a workflow
# may feed an input from data it does not control, and a value printed to
# the log could read as a workflow command.
#
# Usage: action/inputs.sh install|scan
#   install  the install step: every input, the token by INPUT_API_TOKEN_SET
#            only, since that step never receives the token itself
#   scan     the scan step: the inputs the scan uses (scan.sh checks the
#            token it holds)
#
# Written for bash 3.2, the bash of the macOS runner images.
#
# Requires: bash 3.2+.
set -euo pipefail
export LC_ALL=C

# A release version without its v, as scripts/release-tag.sh accepts tags.
readonly VERSION_PATTERN='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(alpha|beta|rc)\.[1-9][0-9]*)?$'
readonly PROJECT_PATTERN='^[1-9][0-9]{0,18}$'
# A subset of Go's duration syntax, which the CLI parses.
readonly TIMEOUT_PATTERN='^[1-9][0-9]{0,4}[smh]$'

log() {
  printf 'stateradar action: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

check_boolean() {
  local name="${1}" value="${2}"
  case "${value}" in
    true | false) ;;
    *) die "input ${name} must be 'true' or 'false'" ;;
  esac
}

check_scan_inputs() {
  local state="${INPUT_STATE_FILE:-}"
  [[ "${INPUT_PROJECT_ID:-}" =~ ${PROJECT_PATTERN} ]] || die "input project-id must be the project's id, a positive whole number"
  [[ -n "${state}" ]] || die "input state-file is empty: give the path of a state file an earlier step wrote, or set install-only: 'true' and pipe the state into stateradar scan yourself"
  # "-" would make the CLI read standard input, and a leading "-" could read
  # as a flag; scan.sh passes the path after "--" as well.
  [[ "${state}" != -* ]] || die "input state-file must be a path, not '-' or anything else that starts with '-'; write ./ before a relative path that does"
  case "${state}" in
    *$'\n'* | *$'\r'*) die "input state-file must not hold a line break" ;;
    *) ;;
  esac
  [[ -f "${state}" && -r "${state}" ]] || die "input state-file does not name a readable regular file"
  check_boolean fail-on-drift "${INPUT_FAIL_ON_DRIFT:-}"
  [[ "${INPUT_TIMEOUT:-}" =~ ${TIMEOUT_PATTERN} ]] || die "input timeout must be a whole number followed by s, m or h, such as 15m"
}

check_install() {
  [[ "${INPUT_VERSION:-}" =~ ${VERSION_PATTERN} ]] || die "input version must be a release version without the v, such as 0.2.0 or 0.2.0-rc.1"
  check_boolean install-only "${INPUT_INSTALL_ONLY:-}"
  if [[ "${INPUT_INSTALL_ONLY}" == "true" ]]; then
    [[ -z "${INPUT_STATE_FILE:-}" && -z "${INPUT_PROJECT_ID:-}" && "${INPUT_API_TOKEN_SET:-}" == "false" ]] ||
      die "install-only: 'true' runs no scan, so it takes no state-file, project-id or api-token; pass the token to the env of the step that runs stateradar scan"
    return 0
  fi
  [[ "${INPUT_API_TOKEN_SET:-}" == "true" ]] || die "input api-token is empty: pass the project's machine API token from a secret"
  check_scan_inputs
}

main() {
  [[ "$#" -eq 1 ]] || die "usage: action/inputs.sh install|scan"
  case "${1}" in
    install) check_install ;;
    scan) check_scan_inputs ;;
    *) die "usage: action/inputs.sh install|scan" ;;
  esac
}

main "$@"
