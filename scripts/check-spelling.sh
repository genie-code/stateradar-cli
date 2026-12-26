#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Fails on a British spelling in a tracked file, as misspell finds it with
# -locale US and the words of scripts/spelling-words.csv. It guards against
# accidental drift, not against someone who edits the check too. Each
# StateRadar repository keeps a copy of this script, its test and the word
# list, identical but for the license header of the public repository's two
# scripts; change them together.
#
# Not read: files and directories named like env files (.env*, *.env, *.env.*),
# go.sum, symlinks, submodules and the two lists of this check. misspell skips
# files it takes for binary and directories such as CVS. An ASCII apostrophe
# is checked as a double quote, since misspell takes it as part of a word.
#
# Can be missed: a word glued to a digit or to an ASCII letter (colour2,
# %scolour); a lowercase word right after a backslash; camelCase and other
# mixed case; URLs and what follows one up to the next space; email addresses
# and dotted lowercase names; and, after a slash at the start of a line or
# after a space, a tab, "(", "[" or another slash, the rest of that word, or of
# the brackets on that line. File and directory names are not checked.
#
# The word list is misspell's -dict: British word,American word. Every run
# also gives misspell each British word of its own US list and of the word
# list, and fails unless each is reported with its American word.
#
# A line that has to keep its spelling is listed in scripts/spelling-allow.txt
# as path:line, the line exactly as the file holds it. The entry allows every
# line of that file with exactly that text and no other line, and one that
# allows nothing fails the check.
#
# Go downloads and builds misspell in a container on the machine's network
# that sees no file of the repository; it runs in containers with no network,
# on a copy of the tracked files. What either leaves is not trusted: a link in
# place of a file of the tool, or a result for a file that was not copied,
# fails the check.
#
# Usage: scripts/check-spelling.sh
#          builds misspell, tests this check with it, checks the repository
#        scripts/check-spelling.sh --tool DIR
#          checks the repository with DIR/misspell
#
# Requires: bash 4.4+, git 2.38+, docker, GNU tar, GNU sed, xargs, sort, comm,
# cut, tr, cp, mktemp, id, and in the environment MISSPELL_IMAGE (a golang
# image) and MISSPELL_VERSION, which the Makefile sets.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'check-spelling: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
# File names are bytes: in a UTF-8 locale a regular expression does not match a
# name that is not valid UTF-8.
export LC_ALL=C

readonly WORDS="scripts/spelling-words.csv"
readonly ALLOW="scripts/spelling-allow.txt"
readonly TEST="scripts/test-check-spelling.sh"
# misspell's main list of typos outranks its US list and the word list. These
# rules of it match the start of British words, which then passed unreported,
# so -i drops them. -i is for that only: never name a British word in it, and
# never use it for an exception.
readonly SHADOWING="capitalis,criticis,crystallis,energis,fossilis,generalis,immortalis,intellectualis,\
internation,liberalis,magnetis,mechanis,monopolis,nationalis,normalis,patronis,personalis,radicalis,\
regularis,specialis,weas"
# The British words of both lists, added to the copy as a file of their own: a
# run that does not report each of them has proved nothing.
readonly CONTROL=".spelling-control"
readonly FORMAT=$'{{.Filename}}\t{{.Line}}\t{{.Original}}\t{{.Corrected}}'
readonly RESULT_RE=$'^([^\t]+)\t([1-9][0-9]*)\t([^\t]+)\t([^\t]+)$'
# Matched in any letter case against /path/, so it applies to every component
# of a path. env.example matches neither part.
readonly ENV_FILE_RE='/([^/]*\.env(\.[^/]*)?|\.envrc(\.[^/]*)?)/'
# The pathspecs leave env files out before git so much as names them.
readonly ENV_PATHSPECS=(
  ':(exclude,glob,icase)**/.env*' ':(exclude,glob,icase)**/.env*/**'
  ':(exclude,glob,icase)**/*.env' ':(exclude,glob,icase)**/*.env/**'
  ':(exclude,glob,icase)**/*.env.*' ':(exclude,glob,icase)**/*.env.*/**'
)
# Characters a --mount value takes as they are.
readonly MOUNT_RE='^/[A-Za-z0-9._/-]+$'
readonly IMAGE="${MISSPELL_IMAGE:-}"
readonly VERSION="${MISSPELL_VERSION:-}"

WORK_DIR=""
CONFINED=()

log() {
  printf 'check-spelling: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

cleanup() {
  if [[ -n "${WORK_DIR}" ]]; then
    rm -rf -- "${WORK_DIR:?}"
  fi
}

# What the caller exported can change what git and tar do here: TAR_OPTIONS can
# leave files out, GIT_INDEX_FILE names another list of files. The rest stays,
# since docker takes its settings from the environment.
clear_environment() {
  local names
  local -a git_vars=()
  names="$(git rev-parse --local-env-vars)"
  mapfile -t git_vars <<<"${names}"
  unset "${git_vars[@]}" TAR_OPTIONS CDPATH \
    GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
}

# install_tool DIR: misspell, and the US list of its release, which the control
# is made from. The container copies the list: a copy made here would follow the
# links that the container can put in DIR, to any file of the machine.
install_tool() {
  # shellcheck disable=SC2016 # reason: the container's shell expands these
  docker run --network host "${CONFINED[@]}" \
    --env HOME=/tmp --env GOPATH=/tmp/go --env GOCACHE=/tmp/go-build --env GOBIN=/tool \
    --env GOTOOLCHAIN=local --env CGO_ENABLED=0 \
    --env GOMODCACHE=/tmp/mod \
    --mount "type=bind,source=${1},target=/tool" \
    "${IMAGE}" sh -c 'go install "github.com/golangci/misspell/cmd/misspell@${1}" &&
      cp "/tmp/mod/github.com/golangci/misspell@${1}/words_us.go" /tool/words_us.go' sh "${VERSION}" >&2 ||
    die "cannot build misspell ${VERSION} and copy its US list"
}

# refuse_linked_tool DIR: before anything here reads or mounts a file of DIR.
refuse_linked_tool() {
  local file
  for file in misspell words_us.go; do
    [[ -f "${1}/${file}" && ! -L "${1}/${file}" ]] ||
      die "the tool's ${file} must be a regular file, not missing or a symlink"
  done
}

# git lists the tracked dir/file although dir became a symlink since, and the
# file would then be read through the link, from outside the repository.
refuse_symlinked_parent() {
  local parent="${1}"
  while [[ "${parent}" == */* ]]; do
    parent="${parent%/*}"
    [[ ! -L "${parent}" ]] ||
      die "${parent} is a symlink with tracked files below it; commit or undo that change first"
  done
}

# copy_tracked DIR: the tracked files that are checked, as the working tree
# holds them. Their names go to WORK_DIR/files.
copy_tracked() {
  local tree="${1}" entry path env_file
  git ls-files -z --format='%(objectmode) %(path)' -- . "${ENV_PATHSPECS[@]}" \
    >"${WORK_DIR}/index" || die "git ls-files failed"
  : >"${WORK_DIR}/files"
  while IFS= read -r -d '' entry; do
    # Mode 100644 or 100755: a file, not a symlink or a submodule.
    [[ "${entry}" == 100* ]] || continue
    path="${entry#* }"
    shopt -s nocasematch
    env_file=0
    [[ ! "/${path}/" =~ ${ENV_FILE_RE} ]] || env_file=1
    shopt -u nocasematch
    ((env_file == 0)) || continue
    case "${path}" in
      "${WORDS}" | "${ALLOW}" | go.sum | */go.sum) continue ;;
      *) ;;
    esac
    [[ "${path}" != *[[:cntrl:]]* ]] || die "a tracked file name holds a control character"
    # path:line of an allow entry would name a line of another file too.
    [[ "${path}" != *:* ]] || die "${path}: a tracked file name with a colon makes allow entries ambiguous; rename it"
    refuse_symlinked_parent "${path}"
    # A link put in a file's place would be followed, to a file that may not
    # be one to read.
    [[ -f "${path}" && ! -L "${path}" ]] ||
      die "${path} is tracked as a file and is not one in the working tree; stage its removal or its change"
    printf '%s\0' "${path}" >>"${WORK_DIR}/files"
  done <"${WORK_DIR}/index"
  [[ -s "${WORK_DIR}/files" ]] || die "no tracked file to check"
  tar -cf - --no-recursion --null --verbatim-files-from -T "${WORK_DIR}/files" |
    tar -xf - -C "${tree}" || die "cannot copy the tracked files"
}

# quote_apostrophes FROM TO: a copy of the copied files in which each ASCII
# apostrophe is a double quote. misspell takes an apostrophe as part of a word,
# and so reports no word that touches one. A space would not do: it would turn
# a quoted path into one that misspell does not look into.
quote_apostrophes() {
  local from="${1}" to="${2}"
  cp -R -- "${from}/." "${to}/" || die "cannot copy the tracked files"
  (cd -- "${to}" && xargs -0 sed -i "s/'/\"/g" -- <"${WORK_DIR}/files") ||
    die "cannot rewrite the apostrophes"
}

# run_misspell TREE TOOL_DIR: leaves what misspell printed in WORK_DIR/found.
run_misspell() {
  local tree="${1}" tool="${2}" status=0
  [[ ! -e "${tree}/${CONTROL}" ]] || die "${CONTROL} is a name this check uses; rename the tracked file"
  # A line of the US list that is not read stays as it is, and fails the run
  # as a word that was not reported.
  sed -e '/"/!d' -e 's/^[[:space:]]*"\([a-z]*\)", "\([a-z]*\)",$/\1,\2/' \
    "${tool}/words_us.go" >"${WORK_DIR}/pairs"
  [[ -s "${WORK_DIR}/pairs" ]] || die "cannot read misspell's US list"
  cat -- "${WORDS}" >>"${WORK_DIR}/pairs"
  cut -d, -f1 "${WORK_DIR}/pairs" >"${tree}/${CONTROL}"
  tr ',' '\t' <"${WORK_DIR}/pairs" | sort -u >"${WORK_DIR}/expected"
  cp -- "${WORDS}" "${WORK_DIR}/words.csv"
  docker run --network none "${CONFINED[@]}" --workdir /src \
    --mount "type=bind,source=${tree},target=/src,readonly" \
    --mount "type=bind,source=${tool},target=/tool,readonly" \
    --mount "type=bind,source=${WORK_DIR}/words.csv,target=/words.csv,readonly" \
    "${IMAGE}" /tool/misspell -locale US -dict /words.csv -i "${SHADOWING}" -f "${FORMAT}" . \
    >"${WORK_DIR}/found" 2>"${WORK_DIR}/errors" || status=$?
  # misspell reports a file it cannot read on standard error and goes on.
  if [[ "${status}" -ne 0 || -s "${WORK_DIR}/errors" ]]; then
    cat -- "${WORK_DIR}/errors" >&2
    die "misspell failed (exit status ${status}, standard error above)"
  fi
}

# report LINES: the files as they are, from which an allow entry's line is
# taken. Fails for a finding on a line that is not allowed, and for an
# allow entry that no finding used.
report() {
  local lines="${1}" entry result file number word fix key
  local -a missing=()
  local -A allowed=() used=() copied=()
  local -i refused=0 unused=0

  while IFS= read -r entry || [[ -n "${entry}" ]]; do
    [[ -z "${entry}" || "${entry}" == "#"* ]] || allowed["${entry}"]=1
  done <"${ALLOW}"
  # The slash keeps a file named @ or * from being a subscript for all of them.
  while IFS= read -r -d '' file; do
    copied["/${file}"]=1
  done <"${WORK_DIR}/files"

  sort -t $'\t' -k1,1 -k2,2n "${WORK_DIR}/found" >"${WORK_DIR}/sorted"
  while IFS= read -r result; do
    [[ "${result}" =~ ${RESULT_RE} ]] || die "cannot read what misspell printed: ${result}"
    file="${BASH_REMATCH[1]}"
    number="${BASH_REMATCH[2]}"
    word="${BASH_REMATCH[3]}"
    fix="${BASH_REMATCH[4]}"
    if [[ "${file}" == "${CONTROL}" ]]; then
      printf '%s\t%s\n' "${word}" "${fix}" >&3
      continue
    fi
    # The name is what the container printed; ../ in it would lead to any file
    # of the machine, whose line is then printed.
    [[ -n "${copied["/${file}"]:-}" ]] || die "misspell reported a file it was not given: ${file}"
    key="$(sed -n "${number}{p;q;}" "${lines}/${file}")"
    key="${file}:${key}"
    if [[ -n "${allowed["${key}"]:-}" ]]; then
      used["${key}"]=1
    else
      log "${file}:${number}: \"${word}\" is British or misspelled, use \"${fix}\""
      printf '%s\n' "${key}" >&2
      refused+=1
    fi
  done <"${WORK_DIR}/sorted" 3>"${WORK_DIR}/reported"

  sort -u "${WORK_DIR}/reported" | comm -23 "${WORK_DIR}/expected" - >"${WORK_DIR}/missing"
  mapfile -t missing <"${WORK_DIR}/missing"
  if ((${#missing[@]} > 0)); then
    printf '%s\n' "${missing[@]:0:5}" >&2
    die "misspell did not report ${#missing[@]} word(s) of the lists as written (first ones above), so the run proves nothing"
  fi

  for key in "${!allowed[@]}"; do
    if [[ -z "${used["${key}"]:-}" ]]; then
      log "${ALLOW} has an entry that allows nothing: ${key}"
      unused+=1
    fi
  done

  if ((refused > 0)); then
    log "fix the spelling; for a line that has to keep it, add the line printed under the finding to ${ALLOW}"
  fi
  ((refused == 0 && unused == 0)) || die "${refused} finding(s), ${unused} unused allow entry(ies)"
}

main() {
  local tool="" list script_dir uid gid
  if [[ $# -eq 2 && "${1}" == "--tool" ]]; then
    tool="${2}"
  elif [[ $# -ne 0 ]]; then
    die "usage: check-spelling.sh [--tool DIR]"
  fi
  [[ -n "${IMAGE}" && -n "${VERSION}" ]] || die "MISSPELL_IMAGE and MISSPELL_VERSION are not set; run make spelling"
  script_dir="$(dirname -- "${BASH_SOURCE[0]}")"
  clear_environment
  cd -- "${script_dir}/.."
  for list in "${WORDS}" "${ALLOW}"; do
    [[ -f "${list}" && ! -L "${list}" && -r "${list}" ]] ||
      die "${list} must be a readable regular file, not missing or a symlink"
  done
  [[ -s "${WORDS}" ]] || die "${WORDS} is empty"

  uid="$(id -u)"
  gid="$(id -g)"
  CONFINED=(--rm --read-only --cap-drop ALL --security-opt no-new-privileges
    --user "${uid}:${gid}" --mount "type=tmpfs,target=/tmp")
  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  WORK_DIR="$(mktemp -d)"
  [[ "${WORK_DIR}" =~ ${MOUNT_RE} ]] ||
    die "temporary directory ${WORK_DIR} has characters a mount cannot take; set TMPDIR"

  if [[ -z "${tool}" ]]; then
    tool="${WORK_DIR}/tool"
    mkdir -- "${tool}"
    install_tool "${tool}"
    refuse_linked_tool "${tool}"
    "${TEST}" "${tool}"
  else
    refuse_linked_tool "${tool}"
  fi

  mkdir -- "${WORK_DIR}/lines" "${WORK_DIR}/tree"
  copy_tracked "${WORK_DIR}/lines"
  quote_apostrophes "${WORK_DIR}/lines" "${WORK_DIR}/tree"
  run_misspell "${WORK_DIR}/tree" "${tool}"
  report "${WORK_DIR}/lines"
  log "no British spelling in the tracked files read"
}

main "$@"
