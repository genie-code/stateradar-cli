#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Appends one step output to the file GITHUB_OUTPUT names, in the multiline
# form NAME<<DELIMITER with a random delimiter, the way the actions toolkit
# writes one, so a line break in the value cannot start a second output. A
# value that holds the toolkit's delimiter prefix is refused, which also
# refuses one holding the delimiter itself. The callers pass only values
# they mapped or checked themselves; this is the second guard, not the
# first.
#
# Usage: action/set-output.sh NAME VALUE
#
# Written for bash 3.2, the bash of the macOS runner images.
#
# Requires: bash 3.2+, od, tr and /dev/urandom.
set -euo pipefail
export LC_ALL=C

readonly DELIMITER_PREFIX="ghadelimiter_"

log() {
  printf 'stateradar action: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

main() {
  [[ "$#" -eq 2 ]] || die "usage: action/set-output.sh NAME VALUE"
  local name="${1}" value="${2}" random delimiter
  [[ "${name}" =~ ^[a-z][a-z0-9-]{0,62}$ ]] || die "set-output: not an output name"
  [[ -n "${GITHUB_OUTPUT:-}" ]] || die "GITHUB_OUTPUT is not set; run this action in a GitHub Actions job"
  case "${value}" in
    *"${DELIMITER_PREFIX}"*) die "the value of output ${name} holds ${DELIMITER_PREFIX}, so it is not written" ;;
    *) ;;
  esac
  random="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" || die "could not read random bytes for the output delimiter"
  [[ "${random}" =~ ^[0-9a-f]{32}$ ]] || die "could not read random bytes for the output delimiter"
  delimiter="${DELIMITER_PREFIX}${random}"
  printf '%s<<%s\n%s\n%s\n' "${name}" "${delimiter}" "${value}" "${delimiter}" >>"${GITHUB_OUTPUT}"
}

main "$@"
