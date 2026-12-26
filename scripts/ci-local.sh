#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Runs the checks of .github/workflows/ci.yml locally, against a clean
# checkout of a commit, so a broken commit is caught before it is pushed
# instead of after a CI run fails.
#
# Usage: scripts/ci-local.sh [commit]   (default: HEAD)
#
# The commit is checked out into a temporary worktree, so uncommitted changes
# and untracked files play no part, just as in CI. Every CI job runs exactly
# one step of its own, `make <job>`; the script runs the same targets in the
# worktree, except that the tests run as `make test-isolated`, in a container
# with no network, after `make isolation-check` showed that it isolates. It
# refuses a ci.yml whose job list or run steps differ from what it mirrors,
# so a job added to CI without a local counterpart fails here instead of
# going unchecked. It reads only ci.yml: the release workflow is checked by
# make actionlint and make release-check (DEVELOPMENT.md).
#
# Requires: bash 4.4+, git, go, make, docker (daemon running), awk, GNU sed,
# GNU tar, sort, comm, cut, paste, mktemp, xargs, jq (make actionlint and
# release-check), and for make release-check bwrap (Linux only), zip, unzip,
# sha256sum, od and tr (the latter two for the Action's tests).
set -euo pipefail

# Checked first, in syntax bash 3.2 (the macOS default) still parses, so an
# old bash gets this message rather than a syntax error.
if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'ci-local: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
# Command substitutions do not inherit set -e without this.
shopt -s inherit_errexit

readonly WORKFLOW=".github/workflows/ci.yml"
# The CI jobs this script mirrors, sorted.
readonly MIRRORED_JOBS=(actionlint lint release-check shellcheck test vuln)

WORK_DIR=""
WORKTREE_ADDED=""
REPO_ROOT=""
CURRENT_STEP=""

log() {
  printf 'ci-local: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

cleanup() {
  local status=$?
  if [[ "${status}" -ne 0 && -n "${CURRENT_STEP}" ]]; then
    log "${CURRENT_STEP} failed"
  fi
  if [[ -n "${WORKTREE_ADDED}" ]]; then
    git -C "${REPO_ROOT}" worktree remove --force "${WORK_DIR}/src" || log "could not remove worktree ${WORK_DIR}/src"
  fi
  if [[ -n "${WORK_DIR}" ]]; then
    rm -rf "${WORK_DIR}" || log "could not remove ${WORK_DIR}"
  fi
}

check_prerequisites() {
  local tool
  for tool in git go make docker awk sed sort comm cut paste mktemp xargs jq bwrap tar zip unzip sha256sum od tr; do
    command -v "${tool}" >/dev/null || die "${tool} is required"
  done
  docker info --format '{{.ServerVersion}}' >/dev/null || die "the docker daemon is not reachable"
}

# Prints "job<TAB>run step" for every run step of every job in the workflow,
# and "job<TAB>" for a job that has none.
workflow_steps() {
  awk '
    /^jobs:/ { in_jobs = 1; next }
    in_jobs && /^[^ #]/ { in_jobs = 0 }
    !in_jobs { next }
    /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
      job = $0; sub(/^  /, "", job); sub(/:.*/, "", job)
      print job "\t"
      next
    }
    /^[[:space:]]+(- )?run:/ {
      step = $0; sub(/^[[:space:]]+(- )?run:[[:space:]]*/, "", step)
      print job "\t" step
    }
  ' "${WORK_DIR}/src/${WORKFLOW}"
}

check_jobs_mirrored() {
  local steps jobs job runs
  steps="$(workflow_steps)"
  jobs="$(cut -f1 <<<"${steps}" | sort -u | paste -sd ' ')"
  if [[ "${jobs}" != "${MIRRORED_JOBS[*]}" ]]; then
    die "${WORKFLOW} has jobs '${jobs}' but this script mirrors '${MIRRORED_JOBS[*]}'; update scripts/ci-local.sh"
  fi
  for job in "${MIRRORED_JOBS[@]}"; do
    runs="$(awk -F '\t' -v job="${job}" '$1 == job && $2 != "" { print $2 }' <<<"${steps}")"
    if [[ "${runs}" != "make ${job}" ]]; then
      die "job ${job} in ${WORKFLOW} must run exactly one step, make ${job}, for this script to mirror it; it runs '${runs//$'\n'/ | }'"
    fi
  done
}

# CI sets up the Go release the workflow names; a local toolchain of another
# release could pass where CI fails.
check_go_version() {
  local want local_version
  want="$(sed -nE "s/^[[:space:]]+go-version: '([0-9.]+)'.*/\\1/p" "${WORK_DIR}/src/${WORKFLOW}" | sort -u)"
  if [[ -z "${want}" || "${want}" == *$'\n'* ]]; then
    die "${WORKFLOW} must name exactly one go-version, found '${want//$'\n'/, }'"
  fi
  local_version="$(cd "${WORK_DIR}/src" && go env GOVERSION)"
  case "${local_version}" in
    "go${want}" | "go${want}."* | "go${want}-"*) ;;
    *) die "CI builds with Go ${want}, the local toolchain is ${local_version}" ;;
  esac
}

# Runs make without the variables GNU make takes as its own configuration,
# which CI never sets and which can turn a failing target into a pass, and
# without the variable that says this is a runner GitHub hosts, where
# scripts/run-sandboxed.sh runs its command without a sandbox.
run_make() {
  env -u MAKEFLAGS -u GNUMAKEFLAGS -u MAKEFILES -u .SHELLFLAGS -u RUNNER_ENVIRONMENT make "$@"
}

run_target() {
  cd "${WORK_DIR}/src"
  run_make "${1}"
}

main() {
  local requested="${1:-HEAD}"
  local commit job target git_vars git_local_vars

  # Run from a linked worktree or a hook, git exports GIT_DIR and friends
  # pointing at that worktree; githooks(5) says to clear them before working
  # in another one.
  git_vars="$(git rev-parse --local-env-vars)"
  mapfile -t git_local_vars <<<"${git_vars}"
  unset "${git_local_vars[@]}"

  REPO_ROOT="$(git rev-parse --show-toplevel)"
  commit="$(git -C "${REPO_ROOT}" rev-parse --verify --quiet "${requested}^{commit}")" || die "not a commit: ${requested}"
  check_prerequisites
  # CI has no go.work; one in a parent directory would reach into the worktree.
  export GOWORK=off

  trap cleanup EXIT
  WORK_DIR="$(mktemp -d)"
  # Hooks off: no post-checkout hook has any business in this checkout.
  git -C "${REPO_ROOT}" -c core.hooksPath=/dev/null worktree add --quiet --detach "${WORK_DIR}/src" "${commit}"
  WORKTREE_ADDED=1
  log "checking ${commit:0:12} in a clean checkout (uncommitted changes are not included)"

  check_jobs_mirrored
  check_go_version
  for job in isolation-check "${MIRRORED_JOBS[@]}"; do
    target="${job}"
    if [[ "${job}" == "test" ]]; then
      target="test-isolated"
    fi
    CURRENT_STEP="make ${target}"
    log "${CURRENT_STEP}"
    (run_target "${target}")
  done
  CURRENT_STEP=""
  log "all CI checks passed for ${commit:0:12}"
}

main "$@"
