#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Prints the sha256 of a file as 64 lowercase hex digits. GNU sha256sum is
# used where it exists, else shasum, which the macOS runner images have. The
# file is read from standard input, so no file name can change the format of
# the tool's output line.
#
# Usage: action/sha256.sh FILE
#
# Written for bash 3.2, the bash of the macOS runner images.
#
# Requires: bash 3.2+, and sha256sum or shasum.
set -euo pipefail
export LC_ALL=C

log() {
  printf 'stateradar action: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

main() {
  [[ "$#" -eq 1 ]] || die "usage: action/sha256.sh FILE"
  local file="${1}" line digest
  [[ -f "${file}" ]] || die "sha256: not a regular file"
  if command -v sha256sum >/dev/null; then
    line="$(sha256sum <"${file}")" || die "sha256sum failed"
  elif command -v shasum >/dev/null; then
    line="$(shasum -a 256 <"${file}")" || die "shasum failed"
  else
    die "sha256sum or shasum is required"
  fi
  digest="${line%% *}"
  [[ "${digest}" =~ ^[0-9a-f]{64}$ ]] || die "could not read a sha256 from the checksum tool"
  printf '%s\n' "${digest}"
}

main "$@"
