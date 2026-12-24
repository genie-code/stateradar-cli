#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Builds the CLI inside the container of scripts/run-isolated.sh, starts a
# fake API there (internal/fakeapi), runs a command that finds both, and
# exits with its status. Anywhere else it starts nothing.
#
# Usage: scripts/run-isolated.sh scripts/with-fake-api.sh [COMMAND [ARGUMENT...]]
#
#   scripts/run-isolated.sh scripts/with-fake-api.sh stateradar scan --wait /tmp/state.tfstate
#
# Without a command it runs the one above. The command finds the CLI on PATH,
# a small made-up state in /tmp/state.tfstate, and the CLI's variables set to
# the fake API's address, a made-up token and the fake API's one project.
#
# Requires: bash 4.4+, go (in the image run-isolated.sh uses).
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'with-fake-api: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit

readonly BIN_DIR="/tmp/bin"
readonly STATE_FILE="/tmp/state.tfstate"
readonly HOST="127.0.0.1"
readonly PORT=8080
readonly START_ATTEMPTS=50

FAKE_PID=""

log() {
  printf 'with-fake-api: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# /entry.sh is what run-isolated.sh mounts and starts first; it made its
# checks before this script could run.
require_isolated_run() {
  [[ -f /entry.sh ]] \
    || die "this is no isolated run, so nothing was started; use scripts/run-isolated.sh scripts/with-fake-api.sh [COMMAND]"
}

stop_fake() {
  if [[ -n "${FAKE_PID}" ]]; then
    # reason: one that already ended needs no signal.
    kill -TERM "${FAKE_PID}" 2>/dev/null || true
  fi
}

wait_until_listening() {
  local attempt
  for ((attempt = 0; attempt < START_ATTEMPTS; attempt++)); do
    kill -0 "${FAKE_PID}" 2>/dev/null || die "the fake API ended before it listened"
    # reason: a refused connection is the normal answer until it listens.
    if (exec 3<>"/dev/tcp/${HOST}/${PORT}") 2>/dev/null; then
      return 0
    fi
    sleep 0.1
  done
  die "the fake API did not listen on ${HOST}:${PORT}"
}

main() {
  local status=0
  require_isolated_run
  cd /src
  if [[ "$#" -eq 0 ]]; then
    set -- stateradar scan --wait "${STATE_FILE}"
  fi
  log "building the CLI and the fake API"
  mkdir "${BIN_DIR}"
  go build -o "${BIN_DIR}/" ./cmd/stateradar ./internal/fakeapi
  printf '{"version":4,"serial":1,"lineage":"fake","resources":[]}\n' >"${STATE_FILE}"

  trap stop_fake EXIT
  "${BIN_DIR}/fakeapi" >&2 &
  FAKE_PID=$!
  wait_until_listening
  export PATH="${BIN_DIR}:${PATH}"
  export STATERADAR_API_URL="http://${HOST}:${PORT}"
  export STATERADAR_API_TOKEN="sr_FAKEtokenFAKEtokenFAKEtokenFAKEtokenFAKEtok"
  export STATERADAR_PROJECT_ID=1
  log "the fake API answers on ${STATERADAR_API_URL}; running: $*"
  "$@" || status=$?
  return "${status}"
}

main "$@"
