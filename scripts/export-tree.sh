#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Copies the files of the git tree it is called in to an empty directory:
# tracked files and untracked ones git does not ignore, as they are in the
# working tree. scripts/run-isolated.sh and scripts/run-sandboxed.sh give what
# they run this copy and never the tree itself, so .git, untracked files git
# ignores and files outside the tree that a symlink points to stay outside.
#
# A name that looks like an environment file is left out, tracked or not, at
# any depth and in any letter case: .env, .env.*, *.env, *.env.*, .envrc and
# .envrc.*. env.example matches none of them. A symlink is copied as a
# symlink, so one that points out of the tree dangles in the sandbox.
#
# Usage: scripts/export-tree.sh DESTINATION
#
# Requires: bash 4.4+, git, GNU tar.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'export-tree: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
# Matched against /path/, so it applies to every component of a path.
readonly ENV_FILE_RE='/([^/]*\.env(\.[^/]*)?|\.envrc(\.[^/]*)?)/'

log() {
  printf 'export-tree: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# What the caller exported can change what git and tar do here: TAR_OPTIONS
# can make tar follow symlinks, GIT_INDEX_FILE names another list of files.
# Only what finds the programs and git's configuration stays.
clear_environment() {
  local name names
  names="$(compgen -e)"
  while IFS= read -r name; do
    case "${name}" in
      PATH | HOME | XDG_CONFIG_HOME) ;;
      *) unset "${name}" ;;
    esac
  done <<<"${names}"
}

# git lists the tracked dir/file although dir became a symlink since, and
# tar would then read the file through the link, from outside the tree.
refuse_symlinked_parent() {
  local parent="${1}"
  while [[ "${parent}" == */* ]]; do
    parent="${parent%/*}"
    if [[ -L "${parent}" ]]; then
      die "$(printf '%q is a symlink with tracked files below it; commit or undo that change first' "${parent}")"
    fi
  done
}

# Reads NUL-terminated paths and passes on those to copy.
select_files() {
  local path
  shopt -s nocasematch
  while IFS= read -r -d '' path; do
    if [[ "/${path}/" =~ ${ENV_FILE_RE} ]]; then
      log "$(printf 'left out %q: named like an environment file' "${path}")"
      continue
    fi
    refuse_symlinked_parent "${path}"
    # A tracked file deleted in the working tree is still listed.
    if [[ -e "${path}" || -L "${path}" ]]; then
      printf '%s\0' "${path}"
    fi
  done
}

main() {
  [[ "$#" -eq 1 ]] || die "usage: scripts/export-tree.sh DESTINATION"
  local destination root present
  clear_environment
  # File names are bytes: in a UTF-8 locale a pattern does not match a name
  # that is not valid UTF-8.
  export LC_ALL=C
  destination="$(cd "${1}" && pwd)"
  present="$(ls -A "${destination}")"
  [[ -z "${present}" ]] || die "${destination} is not empty"
  root="$(git rev-parse --show-toplevel)"
  cd "${root}"
  # --no-recursion: git lists a nested repository as one directory, whose
  # content must not follow.
  git ls-files -z --cached --others --exclude-standard \
    | select_files \
    | tar --create --file=- --no-recursion --null --verbatim-files-from --files-from=- \
    | tar --extract --file=- --directory="${destination}"
}

main "$@"
