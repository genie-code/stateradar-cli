#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Checks the files a release consists of without running any of them: the
# six archives (linux and darwin as tar.gz, windows as zip, each on amd64 and
# arm64) and the checksums file must exist as regular files under the exact
# names, no other stateradar_ file may sit beside them, and the checksums file
# must hold exactly one sha256 line for each archive, which sha256sum
# confirms.
#
# Usage: scripts/check-release-dist.sh DIR VERSION
#   DIR      the directory holding the files (GoReleaser's dist, or the
#            release workflow's download)
#   VERSION  the version in the file names: the tag without its v, or the
#            snapshot version
#
# Requires: bash 4.4+, sha256sum and sort.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'check-release-dist: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit nullglob
export LC_ALL=C

readonly TARGETS=(darwin_amd64 darwin_arm64 linux_amd64 linux_arm64 windows_amd64 windows_arm64)

log() {
  printf 'check-release-dist: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# Prints the expected archive names, one a line, sorted.
expected_archives() {
  local version="${1}" target extension
  for target in "${TARGETS[@]}"; do
    extension="tar.gz"
    if [[ "${target}" == windows_* ]]; then
      extension="zip"
    fi
    printf 'stateradar_%s_%s.%s\n' "${version}" "${target}" "${extension}"
  done
}

# Prints the stateradar_ files directly in the directory, one a line, sorted.
release_files() {
  local dir="${1}" path
  for path in "${dir}"/stateradar_*; do
    if [[ -f "${path}" || -L "${path}" ]]; then
      printf '%s\n' "${path##*/}"
    fi
  done | sort
}

check_files() {
  local dir="${1}" checksums="${2}" expected="${3}" name found
  local -a names
  mapfile -t names <<<"${expected}"
  for name in "${names[@]}"; do
    [[ -f "${dir}/${name}" && ! -L "${dir}/${name}" ]] || die "${name} is missing or not a regular file"
  done
  found="$(release_files "${dir}")"
  [[ "${found}" == "${expected}" ]] || die "found the files '${found//$'\n'/ }', expected '${expected//$'\n'/ }'"
}

# Prints the file names the checksums file lists, sorted, and fails on a line
# that is not a sha256 and a name.
listed_files() {
  local file="${1}" line
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ^[0-9a-f]{64}\ \ (stateradar_[A-Za-z0-9._-]+)$ ]] || die "${file##*/} holds a line that is not a sha256 and an archive name: ${line@Q}"
    printf '%s\n' "${BASH_REMATCH[1]}"
  done <"${file}" | sort
}

check_checksums() {
  local dir="${1}" checksums="${2}" archives="${3}" listed
  listed="$(listed_files "${dir}/${checksums}")"
  [[ "${listed}" == "${archives}" ]] || die "${checksums} lists '${listed//$'\n'/ }', expected '${archives//$'\n'/ }'"
  # The line check and --strict overlap without either covering the other.
  # sha256sum accepts an uppercase hash and one space before the name, which
  # the line check refuses. bash's read drops NUL bytes, so a line with a NUL
  # inside the hash passes the line check, and sha256sum without --strict
  # skips that line as malformed and passes the file; --strict refuses it.
  (cd "${dir}" && sha256sum --check --strict --quiet "${checksums}") || die "an archive does not match ${checksums}"
}

main() {
  [[ "$#" -eq 2 ]] || die "usage: scripts/check-release-dist.sh DIR VERSION"
  local dir="${1}" version="${2}" checksums archives files
  [[ -d "${dir}" ]] || die "${dir} is not a directory"
  checksums="stateradar_${version}_checksums.txt"
  archives="$(expected_archives "${version}")"
  files="$(sort <<<"${archives}"$'\n'"${checksums}")"

  check_files "${dir}" "${checksums}" "${files}"
  check_checksums "${dir}" "${checksums}" "${archives}"
  log "the six archives and ${checksums} are complete and match"
}

main "$@"
