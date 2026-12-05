#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Checks what the release archives hold and that the binary reports the
# version it was built for: each archive must hold exactly LICENSE, README.md
# and the binary, each a regular file, and the linux binary of the Docker
# host's architecture, run in a container with no network, must print
# "stateradar vVERSION". A mistyped -X path still builds; it is caught in
# make release-check's snapshot, which is built without .git. With .git
# present, as in make release-dist, Go stamps the module version from the
# tag, so the binary prints the right version even when -X missed.
#
# Usage: scripts/check-release-binary.sh DIR VERSION IMAGE
#   DIR      the directory holding the archives (GoReleaser's dist)
#   VERSION  the version in the archive names, the tag without its v
#   IMAGE    the image to run the binary in (any linux image; the Makefile
#            passes its pinned GoReleaser image)
#
# Requires: bash 4.4+, docker (daemon running), tar, unzip, cut, mktemp and
# sort.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'check-release-binary: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
export LC_ALL=C

readonly TARGETS=(darwin_amd64 darwin_arm64 linux_amd64 linux_arm64 windows_amd64 windows_arm64)

WORK_DIR=""

log() {
  printf 'check-release-binary: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

cleanup() {
  if [[ -n "${WORK_DIR}" ]]; then
    rm -rf "${WORK_DIR}" || log "could not remove ${WORK_DIR}"
  fi
}

# Prints the member names of an archive, one a line, sorted.
members() {
  local archive="${1}" listing
  if [[ "${archive}" == *.zip ]]; then
    listing="$(unzip -Z1 "${archive}")"
  else
    listing="$(tar -tzf "${archive}")"
  fi
  sort <<<"${listing}"
}

# Prints the type of each member of an archive, one a line: the first
# character of its long listing, "-" for a regular file.
member_types() {
  local archive="${1}" listing
  if [[ "${archive}" == *.zip ]]; then
    # Naming the members ("*") leaves out zipinfo's header and trailer lines.
    listing="$(unzip -Z -s "${archive}" '*')"
  else
    listing="$(tar -tvzf "${archive}")"
  fi
  cut -c1 <<<"${listing}"
}

check_members() {
  local dir="${1}" version="${2}" target archive binary got want types
  for target in "${TARGETS[@]}"; do
    archive="${dir}/stateradar_${version}_${target}.tar.gz"
    binary="stateradar"
    if [[ "${target}" == windows_* ]]; then
      archive="${dir}/stateradar_${version}_${target}.zip"
      binary="stateradar.exe"
    fi
    got="$(members "${archive}")"
    want="$(printf 'LICENSE\nREADME.md\n%s\n' "${binary}" | sort)"
    [[ "${got}" == "${want}" ]] || die "${archive##*/} holds '${got//$'\n'/ }', expected '${want//$'\n'/ }'"
    # The names above pin three members, so three regular files are expected.
    types="$(member_types "${archive}")"
    [[ "${types}" == $'-\n-\n-' ]] || die "${archive##*/} holds a member that is not a regular file (types '${types//$'\n'/ }')"
  done
}

check_version() {
  local dir="${1}" version="${2}" image="${3}" arch archive got want uid gid
  uid="$(id -u)"
  gid="$(id -g)"
  arch="$(docker version --format '{{.Server.Arch}}')"
  case "${arch}" in
    amd64 | arm64) ;;
    *) die "no release binary runs on a Docker host of architecture ${arch}" ;;
  esac
  archive="$(cd "${dir}" && pwd)/stateradar_${version}_linux_${arch}.tar.gz"
  WORK_DIR="$(mktemp -d)"
  tar -xzf "${archive}" -C "${WORK_DIR}" stateradar
  # A relative mount source keeps the path out of docker's CSV mount syntax.
  got="$(cd "${WORK_DIR}" && docker run --rm --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges --user "${uid}:${gid}" \
    --mount type=bind,source=./stateradar,target=/stateradar,readonly \
    --entrypoint /stateradar "${image}" version)"
  want="stateradar v${version}"
  [[ "${got}" == "${want}" ]] || die "the linux_${arch} binary prints '${got}', expected '${want}': is the -X path in .goreleaser.yaml right?"
  log "the linux_${arch} binary prints '${got}'"
}

main() {
  [[ "$#" -eq 3 ]] || die "usage: scripts/check-release-binary.sh DIR VERSION IMAGE"
  local dir="${1}" version="${2}" image="${3}"
  trap cleanup EXIT
  check_members "${dir}" "${version}"
  check_version "${dir}" "${version}" "${image}"
}

main "$@"
