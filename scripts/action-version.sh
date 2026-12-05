#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Prints the default of the version input of the action.yml read from
# standard input. It reads text, not YAML, and accepts one layout only:
#
#   inputs:                      a line of its own, at the top level
#     version:                   a line of its own, indented two spaces
#       ...                      lines indented four spaces or more
#       default: 'X.Y.Z'         exactly one, single-quoted, a release
#                                version without its v
#
# Anything else fails: no inputs: line or two, no version input or two, no
# default line or two, a default in another form or quoting, or a value
# that is not a release version. So a reformatted action.yml stops a release
# instead of being misread. scripts/release-tag.sh compares the value with
# the tag, and scripts/check-action-metadata.sh with the value yq reads, so
# make actionlint fails on a layout this script cannot read.
#
# Usage: scripts/action-version.sh < action.yml
#
# Requires: bash 4.4+.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'action-version: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
export LC_ALL=C

readonly VERSION_PATTERN='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(alpha|beta|rc)\.[1-9][0-9]*)?$'
readonly DEFAULT_LINE="^    default: '([^']*)'\$"

log() {
  printf 'action-version: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

main() {
  [[ "$#" -eq 0 ]] || die "usage: scripts/action-version.sh < action.yml"
  local line section="" inputs=0 versions=0 defaults=0 value=""
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" == "inputs:" ]]; then
      inputs=$((inputs + 1))
      section="inputs"
      continue
    fi
    # A line that is not blank and not indented ends the inputs.
    if [[ "${line}" =~ ^[^[:space:]] ]]; then
      section=""
      continue
    fi
    if [[ "${section}" == "inputs" || "${section}" == "version" ]] && [[ "${line}" =~ ^\ \ [^[:space:]] ]]; then
      section="inputs"
      if [[ "${line}" == "  version:" ]]; then
        versions=$((versions + 1))
        section="version"
      fi
      continue
    fi
    if [[ "${section}" == "version" && "${line}" == "    default:"* ]]; then
      defaults=$((defaults + 1))
      [[ "${line}" =~ ${DEFAULT_LINE} ]] || die "the version input's default is not a single-quoted value on its own line"
      value="${BASH_REMATCH[1]}"
    fi
  done
  [[ "${inputs}" -eq 1 ]] || die "found ${inputs} top-level inputs: lines, expected one"
  [[ "${versions}" -eq 1 ]] || die "found ${versions} version inputs, expected one"
  [[ "${defaults}" -eq 1 ]] || die "the version input has ${defaults} default lines, expected one"
  [[ "${value}" =~ ${VERSION_PATTERN} ]] || die "the version input's default is not a release version without its v, such as 0.2.0"
  printf '%s\n' "${value}"
}

main "$@"
