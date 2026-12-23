#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Runs a command, usually go test or the CLI itself, on a copy of the
# current git tree in a container that can reach nothing but its own
# loopback interface: not the default deployment, not this machine, not the
# internet. It sees no home directory, no file named like an environment file
# and no variable of the caller.
#
# Usage: scripts/run-isolated.sh COMMAND [ARGUMENT...]
#        scripts/run-isolated.sh --image    (print the Go image it uses)
#
#   scripts/run-isolated.sh go test -race -run TestScan ./internal/cli/
#   scripts/run-isolated.sh go run ./cmd/stateradar version
#
# The command gets the working tree's files (scripts/export-tree.sh),
# read-only, at /src, and a writable /tmp that also holds the Go caches, so
# every run compiles from nothing. It gets no standard input.
# scripts/isolated-entry.sh makes the checks its header lists before the
# command starts. Nothing the command writes stays but its output. The module
# has no dependencies, so nothing has to be downloaded; a dependency would
# need a module cache. Docker pulls the image when it does not have it.
#
# Requires: bash 4.4+, git, go, docker (daemon running), GNU tar.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'run-isolated: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit

readonly CONTAINER="stateradar-cli-isolated-$$-${RANDOM}"

WORK_DIR=""
STARTED=""

log() {
  printf 'run-isolated: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

cleanup() {
  # A second signal must not interrupt the removal.
  trap '' TERM INT HUP
  local id
  if [[ -n "${STARTED}" ]]; then
    if ! id="$(docker ps --all --quiet --filter "name=^${CONTAINER}\$")"; then
      log "could not look up the container ${CONTAINER}"
    elif [[ -n "${id}" ]]; then
      docker rm --force "${id}" >/dev/null || log "could not remove the container ${CONTAINER}"
    fi
  fi
  if [[ -n "${WORK_DIR}" ]]; then
    rm -rf "${WORK_DIR}" || log "could not remove ${WORK_DIR}"
  fi
}

# The official image of the exact Go release this machine builds with, so
# there is no version of its own to maintain.
go_image() {
  local version
  version="$(go env GOVERSION)"
  # A toolchain built with experiments adds them after a "-" or a space.
  version="${version%%[- ]*}"
  [[ "${version}" =~ ^go([0-9]+\.[0-9]+(\.[0-9]+|rc[0-9]+))$ ]] || die "no golang image matches the toolchain ${version}"
  printf 'golang:%s\n' "${BASH_REMATCH[1]}"
}

# In the background, because bash runs a trap only once a foreground command
# ended: a signal must remove the container now, not after the tests. The
# mount sources are relative, which keeps a path out of docker's CSV mount
# syntax.
run_command() {
  local image="${1}"
  shift
  local uid gid status=0
  uid="$(id -u)"
  gid="$(id -g)"
  STARTED=1
  docker run --rm --name "${CONTAINER}" --label stateradar-isolated \
    --network none --user "${uid}:${gid}" \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /tmp:rw,exec,nosuid,nodev,mode=1777 \
    --mount type=bind,source=./src,target=/src,readonly \
    --mount type=bind,source=./entry.sh,target=/entry.sh,readonly \
    --entrypoint bash "${image}" /entry.sh "$@" &
  wait "$!" || status=$?
  return "${status}"
}

main() {
  [[ "$#" -gt 0 ]] || die "usage: scripts/run-isolated.sh COMMAND [ARGUMENT...]"
  local tool script_dir root image git_vars git_local_vars
  for tool in git go docker tar; do
    command -v "${tool}" >/dev/null || die "${tool} is required"
  done
  # Under a hook git exports GIT_DIR and friends, which name another tree.
  git_vars="$(git rev-parse --local-env-vars)"
  mapfile -t git_local_vars <<<"${git_vars}"
  unset "${git_local_vars[@]}" CDPATH
  export GOWORK=off

  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  root="$(git rev-parse --show-toplevel)"
  cd "${root}"
  image="$(go_image)"
  if [[ "${1}" == "--image" ]]; then
    printf '%s\n' "${image}"
    return 0
  fi
  trap cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap 'exit 129' HUP
  WORK_DIR="$(mktemp -d)"
  mkdir "${WORK_DIR}/src"
  "${script_dir}/export-tree.sh" "${WORK_DIR}/src"
  cp "${script_dir}/isolated-entry.sh" "${WORK_DIR}/entry.sh"
  cd "${WORK_DIR}"
  log "running in ${image} with no network: $*"
  run_command "${image}" "$@"
}

main "$@"
