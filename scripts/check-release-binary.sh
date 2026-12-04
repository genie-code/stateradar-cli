#!/usr/bin/env bash
#
# Checks what the release archives hold and that the binary reports the
# version it was built for: each archive must hold exactly LICENSE, README.md
# and the binary, and the linux binary of the Docker host's architecture,
# run in a container with no network, must print "stateradar vVERSION". A
# mistyped -X path in the build still builds, and is caught here.
#
# Usage: scripts/check-release-binary.sh DIR VERSION IMAGE
#   DIR      the directory holding the archives (GoReleaser's dist)
#   VERSION  the version in the archive names, the tag without its v
#   IMAGE    the image to run the binary in (any linux image; the Makefile
#            passes its pinned GoReleaser image)
#
# Requires: bash 4.4+, docker (daemon running), tar, unzip, mktemp and sort.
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

check_members() {
  local dir="${1}" version="${2}" target archive binary got want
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
