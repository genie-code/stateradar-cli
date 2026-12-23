#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Runs a command of this repository in a bubblewrap sandbox: on a copy of the
# working tree, with this host's programs, but with no network, no home
# directory, no socket of the host (Docker's included), no file of the tree
# named like an environment file and no variable of the caller. For the test
# scripts whose cases run the CLI, the Action's scripts, the release scripts
# or make with this host's tools; Go tests run in a container
# (scripts/run-isolated.sh).
#
# Usage: scripts/run-sandboxed.sh COMMAND [ARGUMENT...]
#
# The command gets the tree's files (scripts/export-tree.sh) at /src, where
# it starts, and dist/, the build output git ignores, at /src/dist when it
# exists. All of it is read-only; /tmp is new and writable.
# scripts/isolated-entry.sh makes the checks its header lists before the
# command starts.
#
# Without bubblewrap, or where it cannot make a sandbox, the command does not
# run. The one exception is a runner GitHub hosts, where it runs as it is:
# that machine exists for one job.
#
# Requires: bash 4.4+, git, GNU tar and, except there, bwrap (Linux).
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'run-sandboxed: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit

WORK_DIR=""

log() {
  printf 'run-sandboxed: %s\n' "$*" >&2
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

run_in_sandbox() {
  local bwrap="${1}" script_dir="${2}" root="${3}" dir target
  shift 3
  local mounts=(--ro-bind /usr /usr)
  # Links into /usr on most distributions, directories of their own on some.
  for dir in /bin /sbin /lib /lib64; do
    if [[ -L "${dir}" ]]; then
      target="$(readlink "${dir}")"
      mounts+=(--symlink "${target}" "${dir}")
    elif [[ -d "${dir}" ]]; then
      mounts+=(--ro-bind "${dir}" "${dir}")
    fi
  done
  mounts+=(--ro-bind "${WORK_DIR}/src" /src)
  if [[ -d "${root}/dist" ]]; then
    [[ ! -L "${root}/dist" ]] || die "dist must not be a symlink"
    mkdir "${WORK_DIR}/src/dist"
    mounts+=(--ro-bind "${root}/dist" /src/dist)
  fi
  # bwrap applies these in order: the root can turn read-only only once
  # every mount point in it exists. bwrap starts with a PATH and nothing else,
  # because it stays as the sandbox's first process, where the command can
  # read what bwrap was started with in /proc.
  env -i PATH=/usr/bin:/bin "${bwrap}" --unshare-all --die-with-parent --new-session --cap-drop ALL \
    "${mounts[@]}" \
    --ro-bind-try /etc/ld.so.cache /etc/ld.so.cache --ro-bind-try /etc/alternatives /etc/alternatives \
    --ro-bind "${script_dir}/isolated-entry.sh" /entry.sh \
    --proc /proc --dev /dev --tmpfs /tmp --remount-ro / \
    /usr/bin/env bash /entry.sh "$@"
}

main() {
  [[ "$#" -gt 0 ]] || die "usage: scripts/run-sandboxed.sh COMMAND [ARGUMENT...]"
  local bwrap script_dir root git_vars git_local_vars
  # Under a hook git exports GIT_DIR and friends, which name another tree.
  git_vars="$(git rev-parse --local-env-vars)"
  mapfile -t git_local_vars <<<"${git_vars}"
  unset "${git_local_vars[@]}" CDPATH
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  root="$(git rev-parse --show-toplevel)"
  cd "${root}"
  if [[ "${GITHUB_ACTIONS:-}" == "true" && "${RUNNER_ENVIRONMENT:-}" == "github-hosted" ]]; then
    log "a GitHub-hosted runner: running without a sandbox"
    exec "$@"
  fi
  bwrap="$(command -v bwrap)" || die "bwrap (bubblewrap) is required to run this isolated; not running it"
  trap cleanup EXIT
  WORK_DIR="$(mktemp -d)"
  mkdir "${WORK_DIR}/src"
  "${script_dir}/export-tree.sh" "${WORK_DIR}/src"
  run_in_sandbox "${bwrap}" "${script_dir}" "${root}" "$@"
}

main "$@"
