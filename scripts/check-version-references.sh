#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Refuses a version reference that went stale at a release: in each FILE,
# every genie-code/stateradar-cli@vX.Y.Z (with an optional -alpha.N, -beta.N
# or -rc.N) must name the version action.yml installs by default, and every
# STATERADAR_CLI_VERSION: line must be "  STATERADAR_CLI_VERSION: vX.Y.Z"
# with that version. A reference to a moving major tag, such as
# genie-code/stateradar-cli@v0, and a placeholder such as @vX.Y.Z are left
# alone; a reference that starts like a version but is not one, such as
# @v0.2, is refused. A file whose name ends in .gitlab-ci.yml must hold
# exactly one STATERADAR_CLI_VERSION: line. The default is read by
# scripts/action-version.sh, as scripts/release-tag.sh reads it.
#
# It reads text: a reference split across lines, or spelled another way, is
# not seen. It guards against a forgotten update, not against a determined
# author.
#
# Usage: scripts/check-version-references.sh ACTION FILE...
#   ACTION  the action metadata, action.yml
#   FILE    files that name a release of the Action or the CLI
#
# Requires: bash 4.4+ and grep.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'check-version-references: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
export LC_ALL=C

readonly REFERENCE='genie-code/stateradar-cli@v[0-9][0-9A-Za-z.+-]*'
readonly RELEASE='^genie-code/stateradar-cli@v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(alpha|beta|rc)\.[1-9][0-9]*)?$'
readonly MAJOR='^genie-code/stateradar-cli@v(0|[1-9][0-9]*)$'

log() {
  printf 'check-version-references: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# check_file FILE VERSION: prints one line for each stale or malformed
# reference in FILE, and nothing when it has none.
check_file() {
  local file="${1}" version="${2}" found reference line count=0
  found="$(grep -oE -- "${REFERENCE}" "${file}" || true)"
  while IFS= read -r reference; do
    [[ -n "${reference}" ]] || continue
    # A reference at the end of a sentence carries its full stop.
    reference="${reference%.}"
    if [[ "${reference}" =~ ${MAJOR} ]]; then
      continue
    fi
    if [[ ! "${reference}" =~ ${RELEASE} ]]; then
      printf '%s: %s is not a release version\n' "${file}" "${reference}"
    elif [[ "${reference}" != "genie-code/stateradar-cli@v${version}" ]]; then
      printf '%s: %s, not @v%s\n' "${file}" "${reference}" "${version}"
    fi
  done <<<"${found}"
  found="$(grep -E -- '^[[:space:]]*STATERADAR_CLI_VERSION:' "${file}" || true)"
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    count=$((count + 1))
    if [[ "${line}" != "  STATERADAR_CLI_VERSION: v${version}" ]]; then
      printf '%s: %s, not "  STATERADAR_CLI_VERSION: v%s"\n' "${file}" "${line}" "${version}"
    fi
  done <<<"${found}"
  if [[ "${file}" == *.gitlab-ci.yml && "${count}" -ne 1 ]]; then
    printf '%s: %d STATERADAR_CLI_VERSION: lines, expected one\n' "${file}" "${count}"
  fi
}

main() {
  [[ "$#" -ge 2 ]] || die "usage: scripts/check-version-references.sh ACTION FILE..."
  local action="${1}" version file problems=""
  shift
  [[ -f "${action}" ]] || die "${action} is not a file"
  version="$("$(dirname "${BASH_SOURCE[0]}")/action-version.sh" <"${action}")" ||
    die "scripts/action-version.sh cannot read the version default of ${action}"
  for file in "$@"; do
    [[ -f "${file}" ]] || die "${file} is not a file"
    problems+="$(check_file "${file}" "${version}")"
    problems+=$'\n'
  done
  problems="$(grep -v '^$' <<<"${problems}" || true)"
  if [[ -n "${problems}" ]]; then
    log "version references that are not the version action.yml installs (${version}):"
    printf '%s\n' "${problems}" >&2
    exit 1
  fi
  log "$# file(s) name the Action and the CLI at v${version} only"
}

main "$@"
