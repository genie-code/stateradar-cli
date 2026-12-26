#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Tests scripts/check-spelling.sh on git repositories made in a temporary
# directory, each with copies of the script and the word list and an allow
# list of its own. scripts/check-spelling.sh runs it with the misspell it
# built, so make spelling runs it before it checks the repository.
#
# Usage: scripts/test-check-spelling.sh DIR
#        (DIR holds misspell and its words_us.go)
#
# Requires: bash 4.4+, what check-spelling.sh requires, cp, mv, ln, chmod, grep, mkfifo.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'test-check-spelling: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit

# British words written in two halves, so that this file passes the check it
# tests. misspell's own US list has the first; only the word list has the
# second; the third is of the US list and passes unless a rule of misspell's
# main list is dropped.
readonly BRITISH="col""our"
readonly EXTRA="towar""ds"
readonly SHADOWED="special""ise"

SOURCE_DIR=""
TOOL=""
WORK_DIR=""
REPO=""
OUTPUT=""
CASES=0
FAILURES=0

log() {
  printf 'test-check-spelling: %s\n' "$*" >&2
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

new_repo() {
  rm -rf -- "${REPO:?}"
  mkdir -p "${REPO}/scripts"
  cp -- "${SOURCE_DIR}/check-spelling.sh" "${SOURCE_DIR}/spelling-words.csv" "${REPO}/scripts/"
  : >"${REPO}/scripts/spelling-allow.txt"
  git -C "${REPO}" init --quiet
}

# put FILE LINE...
put() {
  local file="${REPO}/${1}"
  shift
  mkdir -p "${file%/*}"
  printf '%s\n' "$@" >"${file}"
}

allow() {
  printf '%s\n' "${1}" >>"${REPO}/scripts/spelling-allow.txt"
}

# track [PATH...]: every file unless paths are named.
track() {
  git -C "${REPO}" -c core.excludesFile=/dev/null add --force -- "${@:-.}"
}

# expect pass|refuse NAME [TEXT [TOOL_DIR|build]]: the check of the repository
# must pass, or fail and print TEXT. With build it is run without --tool.
expect() {
  local want="${1}" name="${2}" text="${3:-}" status=0
  local -a tool=(--tool "${4:-${TOOL}}")
  [[ "${4:-}" != build ]] || tool=()
  CASES=$((CASES + 1))
  OUTPUT="$("${REPO}/scripts/check-spelling.sh" "${tool[@]}" 2>&1)" || status=$?
  if [[ "${want}" == pass && "${status}" -eq 0 ]]; then
    return
  fi
  if [[ "${want}" == refuse && "${status}" -ne 0 && "${OUTPUT}" == *"${text}"* ]]; then
    return
  fi
  FAILURES=$((FAILURES + 1))
  log "FAIL: ${name}: expected to ${want} ${text}, got exit status ${status}:"
  printf '%s\n' "${OUTPUT}" >&2
}

# printed NAME TEXT: the last run of expect printed TEXT too.
printed() {
  CASES=$((CASES + 1))
  [[ "${OUTPUT}" != *"${2}"* ]] || return 0
  FAILURES=$((FAILURES + 1))
  log "FAIL: ${1}: expected the output to hold ${2}"
}

# stand_in NAME [COMMAND]: a copy of the tool's directory, whose misspell only
# runs COMMAND if one is given.
stand_in() {
  mkdir -p "${WORK_DIR}/${1}"
  cp -- "${TOOL}/misspell" "${TOOL}/words_us.go" "${WORK_DIR}/${1}/"
  if [[ $# -eq 2 ]]; then
    printf '#!/bin/sh\n%s\n' "${2}" >"${WORK_DIR}/${1}/misspell"
  fi
  chmod u+w "${WORK_DIR}/${1}/words_us.go"
}

# stub_docker COMMAND: a docker for the build step that starts no container. It
# runs COMMAND in the directory mounted as /tool, where an image can do the
# same, and leaves its arguments beside itself, with DIR for that directory.
stub_docker() {
  # shellcheck disable=SC2016 # reason: the stub expands these
  printf '#!/usr/bin/env bash\nset -eu\n%s\n%s\n' 'for arg; do
  [[ "${arg}" != *,target=/tool ]] || tool="${arg#*source=}"
done
tool="${tool%,target=/tool}"
printf "%s\n" "${*/"${tool}"/DIR}" >"${0%/*}/arguments"
cd -- "${tool}"' "${1}" >"${WORK_DIR}/bin/docker"
  chmod +x "${WORK_DIR}/bin/docker"
}

test_findings() {
  new_repo
  put a.md "a color line"
  put cmd/main.go "// color"
  track
  expect pass "a clean repository"

  put a.md "a color line" "the ${BRITISH} of it"
  track
  expect refuse "a British spelling" "a.md:2: \"${BRITISH}\" is British or misspelled, use \"color\""

  new_repo
  put a.md "we ${SHADOWED} in it" "${SHADOWED^} in it"
  track
  expect refuse "a word behind a dropped rule" "a.md:1: \"${SHADOWED}\" is British or misspelled, use \"specialize\""
  printed "that word with a capital" "a.md:2: \"${SHADOWED^}\" is British or misspelled, use \"Specialize\""

  new_repo
  put tools/gen/main.go "// ${BRITISH}"
  track
  expect refuse "a British spelling in a Go file" "tools/gen/main.go:1:"

  new_repo
  put a.md "turn ${EXTRA} it"
  track
  expect refuse "a word of the word list" "a.md:1: \"${EXTRA}\" is British"

  new_repo
  put a.md "x '${BRITISH}' y" "the ${BRITISH}'s end" "the ${BRITISH}s' end" "'/srv/${BRITISH}/x'"
  track
  expect refuse "a single-quoted word" "a.md:1: \"${BRITISH}\""
  printed "the line as the file holds it" "a.md:x '${BRITISH}' y"
  printed "a possessive" "a.md:2: \"${BRITISH}\""
  printed "a trailing apostrophe" "a.md:3: \"${BRITISH}s\""
  printed "a word in a quoted path" "a.md:4: \"${BRITISH}\""
}

test_allow_list() {
  new_repo
  put a.md "  the '${BRITISH}' stays" "  the '${BRITISH}' stays"
  allow "# why it stays"
  allow ""
  # No newline at the end of the list.
  printf '%s' "a.md:  the '${BRITISH}' stays" >>"${REPO}/scripts/spelling-allow.txt"
  track
  expect pass "each line with an allowed text, under a comment and a blank line"

  put a.md "  the '${BRITISH}' stays" "another ${BRITISH}"
  track
  expect refuse "the same word on another line of the file" "a.md:2:"

  put a.md "  the '${BRITISH}' stays"
  put b.md "  the '${BRITISH}' stays"
  track
  expect refuse "the allowed line in another file" "b.md:1:"

  new_repo
  put a.md "nothing to allow"
  allow "a.md:a line that is gone"
  track
  expect refuse "an unused allow entry" "allows nothing: a.md:a line that is gone"

  new_repo
  put c.md "x:${BRITISH}"
  put c.md:x "${BRITISH}"
  allow "c.md:x:${BRITISH}"
  track
  expect refuse "one entry for the lines of two files" "c.md:x: a tracked file name with a colon"
}

# Each file the check must leave alone also holds a British word; the env
# files and the link's target cannot be read, so that copying one fails.
test_files_left_alone() {
  local name
  local env_files=(.env .env.local .env-local a.env a.env.bak .envrc .envrc.local sub/.env
    upper/.ENV mixed/.Env.local Prod.Env sub/.ENVRC .env.d/token app.env.d/db)
  new_repo
  for name in "${env_files[@]}"; do
    put "${name}" "${BRITISH}"
  done
  track
  for name in "${env_files[@]}"; do
    chmod 000 "${REPO}/${name}"
  done
  expect pass "tracked env files"

  put env.example "# ${BRITISH}"
  track env.example
  expect refuse "env.example, which is not an env file" "env.example:1:"

  new_repo
  put go.sum "${BRITISH}"
  put sub/go.sum "${BRITISH}"
  put a.md "color"
  track
  put untracked.md "${BRITISH}"
  expect pass "go.sum files and an untracked file"

  new_repo
  printf '%s\n' "${BRITISH}" >"${WORK_DIR}/outside"
  chmod 000 "${WORK_DIR}/outside"
  ln -s -- "${WORK_DIR}/outside" "${REPO}/link.md"
  track
  expect pass "a tracked symlink"

  new_repo
  put a.md "color"
  track
  rm -- "${REPO}/a.md"
  ln -s -- "${WORK_DIR}/outside" "${REPO}/a.md"
  expect refuse "a link in a tracked file's place" "a.md is tracked as a file"
  rm -f -- "${WORK_DIR}/outside"

  new_repo
  put dir/sub/a.md "color"
  track
  rm -r -- "${REPO}/dir"
  mkdir -p "${WORK_DIR}/elsewhere/sub"
  printf '%s\n' "${BRITISH}" >"${WORK_DIR}/elsewhere/sub/a.md"
  ln -s -- "${WORK_DIR}/elsewhere" "${REPO}/dir"
  expect refuse "a link in a tracked file's directory's place" "dir is a symlink with tracked files below it"
}

# What the caller exports must not change which files are checked.
test_environment() {
  new_repo
  put a.md "${BRITISH}"
  track
  TAR_OPTIONS='--exclude=*.md' expect refuse "an exported TAR_OPTIONS" "a.md:1:"
  GIT_INDEX_FILE="${WORK_DIR}/no-index" expect refuse "an exported GIT_INDEX_FILE" "a.md:1:"
}

# No container may be on a bridge network. The networks are read from the
# script, so that a container that no case starts is seen too. The patterns are
# spelled so that a check that reads shell text for container starts does not
# take them for one.
test_networks() {
  local starts
  local -r start_re='^[^#]*docker[[:space:]]+(run|create)[[:space:]]'
  local -r confined_re='docker[[:space:]]+(run|create)[[:space:]]+--network[[:space:]]+(none|host)[[:space:]]'
  CASES=$((CASES + 1))
  starts="$(grep -E "${start_re}" "${SOURCE_DIR}/check-spelling.sh")"
  if grep -q -v -E "${confined_re}" <<<"${starts}"; then
    FAILURES=$((FAILURES + 1))
    log "FAIL: a container without --network none or host: ${starts}"
  fi
}

# The build step, with a stand-in for docker and one for this test, which the
# check runs after it. The first build leaves the two files as it should; the
# others leave what the host must not follow or open.
test_build() {
  local private="${WORK_DIR}/private" uid gid want options
  local -x PATH="${WORK_DIR}/bin:${PATH}"
  mkdir -p "${WORK_DIR}/bin"
  new_repo
  printf '#!/bin/sh\necho "the self-test was started" >&2\nexit 1\n' >"${REPO}/scripts/test-check-spelling.sh"
  chmod +x "${REPO}/scripts/test-check-spelling.sh"

  stub_docker 'touch misspell words_us.go'
  expect refuse "a build that leaves regular files" "the self-test was started" build
  uid="$(id -u)"
  gid="$(id -g)"
  want="run --network host --rm --read-only --cap-drop ALL --security-opt no-new-privileges"
  want+=" --user ${uid}:${gid} --mount type=tmpfs,target=/tmp"
  want+=" --env HOME=/tmp --env GOPATH=/tmp/go --env GOCACHE=/tmp/go-build --env GOBIN=/tool"
  want+=" --env GOTOOLCHAIN=local --env CGO_ENABLED=0 --env GOMODCACHE=/tmp/mod"
  want+=" --mount type=bind,source=DIR,target=/tool"
  options="$(<"${WORK_DIR}/bin/arguments")"
  options="${options%%" ${MISSPELL_IMAGE} "*}"
  CASES=$((CASES + 1))
  if [[ "${options}" != "${want}" ]]; then
    FAILURES=$((FAILURES + 1))
    log "FAIL: the build container's options are not the expected ones: ${options}"
  fi

  # With a module cache in the directory too, so that a host that copies the
  # list out of one writes through the link.
  printf 'as it was\n' >"${private}"
  stub_docker "touch misspell
ln -s '${private}' words_us.go
mkdir -p \"mod/github.com/golangci/misspell@\${MISSPELL_VERSION}\"
echo planted >\"mod/github.com/golangci/misspell@\${MISSPELL_VERSION}/words_us.go\""
  expect refuse "a link in the US list's place" "the tool's words_us.go must be a regular file" build
  CASES=$((CASES + 1))
  if [[ "$(<"${private}")" != "as it was" ]]; then
    FAILURES=$((FAILURES + 1))
    log "FAIL: the host wrote through a link that the build container left"
  fi
  stub_docker "touch words_us.go
ln -s '${private}' misspell"
  expect refuse "a link in misspell's place" "the tool's misspell must be a regular file" build
  stub_docker 'touch misspell
mkfifo words_us.go'
  expect refuse "a pipe in the US list's place" "the tool's words_us.go must be a regular file" build
}

test_failures() {
  local name
  new_repo
  expect refuse "no tracked file" "no tracked file to check"

  put a.md "color"
  track
  # A stand-in that runs misspell and says on standard error what the run
  # container should not have: a route out of it, a writable tree, tool or root
  # file system, root or a way to more privileges.
  # shellcheck disable=SC2016 # reason: the stand-in's shell expands these, in the container
  stand_in confined 'test "$(wc -l </proc/net/route)" -le 1 || echo "the run container has a network" >&2
if touch /src/written 2>/dev/null; then echo "the tree is writable" >&2; fi
if touch /tool/written 2>/dev/null; then echo "the tool is writable" >&2; fi
grep -q "^[^ ]* / [^ ]* ro[, ]" /proc/mounts || echo "the root file system is writable" >&2
test "$(id -u)" != 0 || echo "the run container is root" >&2
grep -q "^CapBnd:[[:space:]]*0*$" /proc/self/status || echo "the run container keeps capabilities" >&2
grep -q "^NoNewPrivs:[[:space:]]*1" /proc/self/status || echo "the run container can gain privileges" >&2
exec /tool/real "$@"'
  cp -- "${TOOL}/misspell" "${WORK_DIR}/confined/real"
  expect pass "a confined run container" "" "${WORK_DIR}/confined"
  stand_in exits 'exit 1'
  expect refuse "a failing tool" "misspell failed" "${WORK_DIR}/exits"
  stand_in complains 'echo trouble >&2'
  expect refuse "a tool that writes to standard error" "misspell failed" "${WORK_DIR}/complains"
  stand_in silent 'exit 0'
  expect refuse "a tool that reports nothing" "the run proves nothing" "${WORK_DIR}/silent"
  stand_in garbles 'echo nonsense'
  expect refuse "output that cannot be read" "cannot read what misspell printed" "${WORK_DIR}/garbles"
  # The first name leads from the copy to a file of this test, the second is
  # tracked but not copied.
  printf 'a private line\n' >"${WORK_DIR}/private"
  for name in "../../${WORK_DIR##*/}/private" scripts/spelling-words.csv; do
    stand_in elsewhere "printf '%s\\t1\\tword\\tfix\\n' '${name}'"
    expect refuse "a result for ${name}" "a file it was not given: ${name}" "${WORK_DIR}/elsewhere"
  done
  stand_in linked
  mv -- "${WORK_DIR}/linked/words_us.go" "${WORK_DIR}/linked/list"
  ln -s -- list "${WORK_DIR}/linked/words_us.go"
  expect refuse "a linked file in the directory given" "the tool's words_us.go must be a regular file" "${WORK_DIR}/linked"
  # As after a release whose US list has a word that misspell does not report.
  stand_in unreported
  printf '\t"zzzour", "zzzor",\n' >>"${WORK_DIR}/unreported/words_us.go"
  expect refuse "a listed word that is not reported" "did not report 1 word(s)" "${WORK_DIR}/unreported"
  stand_in no_list
  : >"${WORK_DIR}/no_list/words_us.go"
  expect refuse "a US list that cannot be read" "cannot read misspell's US list" "${WORK_DIR}/no_list"

  rm -- "${REPO}/scripts/spelling-allow.txt"
  expect refuse "no allow list" "spelling-allow.txt must be"
  new_repo
  rm -- "${REPO}/scripts/spelling-words.csv"
  expect refuse "no word list" "spelling-words.csv must be"
  : >"${REPO}/scripts/spelling-words.csv"
  expect refuse "an empty word list" "spelling-words.csv is empty"

  new_repo
  mv -- "${REPO}/scripts/spelling-allow.txt" "${REPO}/allow"
  ln -s -- ../allow "${REPO}/scripts/spelling-allow.txt"
  expect refuse "a symlinked list" "spelling-allow.txt must be"

  new_repo
  # The underscore splits it, so misspell never reports the entry as a whole.
  printf '%s\n' "${BRITISH}_x,color_x" >>"${REPO}/scripts/spelling-words.csv"
  put a.md "color"
  track
  expect refuse "a word of the word list that is not reported" "did not report 1 word(s)"

  new_repo
  put .spelling-control "color"
  track
  expect refuse "a tracked file with the control file's name" "is a name this check uses"

  new_repo
  put $'a\tb.md' "color"
  track
  expect refuse "a control character in a name" "holds a control character"
}

main() {
  local script_dir names
  local git_vars=()
  [[ $# -eq 1 && -x "${1}/misspell" ]] || die "usage: test-check-spelling.sh DIR, where DIR holds misspell"
  TOOL="${1}"
  script_dir="$(dirname -- "${BASH_SOURCE[0]}")"
  SOURCE_DIR="$(cd -- "${script_dir}" && pwd -P)"

  # A caller's GIT_DIR or index would turn the git commands below on its own
  # repository.
  names="$(git rev-parse --local-env-vars)"
  mapfile -t git_vars <<<"${names}"
  unset "${git_vars[@]}"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

  trap cleanup EXIT
  WORK_DIR="$(mktemp -d)"
  REPO="${WORK_DIR}/repo"

  test_findings
  test_allow_list
  test_files_left_alone
  test_environment
  test_networks
  test_build
  test_failures

  [[ "${FAILURES}" -eq 0 ]] || die "${FAILURES} of ${CASES} cases failed"
  log "all ${CASES} cases passed"
}

main "$@"
