#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Tests the rules by which the Makefile takes a tool image from
# tools/Dockerfile (tool_image): exactly one line that starts with FROM and a
# space or a tab and has AS and the stage name as its last two words, reading
# FROM repository:tag AS stage with a tag that starts with a digit or a v and
# a digit. Each case writes a
# Dockerfile of its own into a scratch copy of the Makefile and runs make on
# it: an accepting case must resolve all six image variables to the values
# the case holds, a refusing case must make make stop with the message that
# names the stage, so a refusal for another reason does not pass. A last case
# resolves the repository's own tools/Dockerfile.
#
# Usage: scripts/test-tool-images.sh
#   Run from the repository root: it reads ./Makefile and ./tools/Dockerfile
#   and writes only to a directory of its own. The cases run in the sandbox
#   of scripts/run-sandboxed.sh, where this script starts itself again with
#   --sandboxed.
#
# The cases pin the rules they name. They are samples of input, not a proof
# for every possible line.
#
# Requires: bash 4.4+, what run-sandboxed.sh requires, make, awk, sed, head,
# cp and mktemp.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'test-tool-images: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
export LC_ALL=C

# The stages in the order the Makefile reads them, with the line each gets
# in a case that does not change it.
readonly STAGES=(golangci-lint actionlint yq shellcheck goreleaser golang)
readonly -A BASE_LINES=(
  ["golangci-lint"]="FROM golangci/golangci-lint:v1.0.0 AS golangci-lint"
  ["actionlint"]="FROM rhysd/actionlint:2.0.0 AS actionlint"
  ["yq"]="FROM mikefarah/yq:3.0.0 AS yq"
  ["shellcheck"]="FROM koalaman/shellcheck:v4.0.0 AS shellcheck"
  ["goreleaser"]="FROM goreleaser/goreleaser:v5.0.0 AS goreleaser"
  ["golang"]="FROM golang:6.0 AS golang"
)
readonly SHA="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

WORK_DIR=""
CASES=0
FAILED=0
PROBE_RC=0
PROBE_OUT=""

log() {
  printf 'test-tool-images: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

cleanup() {
  if [[ -n "${WORK_DIR}" ]]; then
    rm -rf -- "${WORK_DIR}"
  fi
}

# write_dockerfile OMITTED_STAGE LINE...: the base lines of every stage but
# the omitted one ("" omits none), then the given lines, one a line.
write_dockerfile() {
  local omitted="${1}" stage
  shift
  mkdir -p "${WORK_DIR}/tools"
  : >"${WORK_DIR}/tools/Dockerfile"
  for stage in "${STAGES[@]}"; do
    if [[ "${stage}" != "${omitted}" ]]; then
      printf '%s\n' "${BASE_LINES[${stage}]}" >>"${WORK_DIR}/tools/Dockerfile"
    fi
  done
  if (($# > 0)); then
    printf '%s\n' "$@" >>"${WORK_DIR}/tools/Dockerfile"
  fi
}

# probe runs make on the scratch copy and prints the six images on one
# line. Make's own flags are dropped as scripts/ci-local.sh does (this also
# drops MAKELEVEL), so a run of make with -w or --trace does not change what
# is printed.
probe() {
  PROBE_RC=0
  PROBE_OUT="$(env -u MAKEFLAGS -u GNUMAKEFLAGS -u MAKEFILES -u MAKELEVEL -u .SHELLFLAGS \
    make -s -C "${WORK_DIR}" -f Makefile -f probe.mk probe 2>&1)" || PROBE_RC=$?
}

pass() {
  CASES=$((CASES + 1))
}

fail() {
  CASES=$((CASES + 1))
  FAILED=$((FAILED + 1))
  log "FAIL: ${1}"
  printf '%s\n' "${PROBE_OUT}" | head -n 3 | sed 's/^/    /' >&2
}

# accept NAME EXPECTED_YQ LINE...: the stage yq is replaced by the lines, and
# make must resolve every image, yq to EXPECTED_YQ.
accept() {
  local name="${1}" want_yq="${2}" want
  shift 2
  write_dockerfile yq "$@"
  want="golangci/golangci-lint:v1.0.0 rhysd/actionlint:2.0.0 ${want_yq} koalaman/shellcheck:v4.0.0 goreleaser/goreleaser:v5.0.0 golang:6.0"
  probe
  if [[ "${PROBE_RC}" -eq 0 && "${PROBE_OUT}" == "${want}" ]]; then pass; else fail "accepting case: ${name}"; fi
}

# refuse NAME LINE...: the stage yq is replaced by the lines, and make must
# stop with the message that names the stage yq.
refuse() {
  local name="${1}"
  shift
  write_dockerfile yq "$@"
  probe
  if [[ "${PROBE_RC}" -ne 0 && "${PROBE_OUT}" == *"has no valid FROM line for the stage yq."* ]]; then
    pass
  else
    fail "refusing case: ${name}"
  fi
}

# refuse_characters PLACE ALLOWED_REGEX TEMPLATE: for every printable ASCII
# character except a blank that the regex does not allow, the template (with
# CHAR for the character) is a line the rule must refuse. The named cases
# above are the readable ones; this closes the rest of the set, so a character
# class that gains one more character is caught.
refuse_characters() {
  local place="${1}" allowed="${2}" template="${3}" code hex char line
  for ((code = 33; code <= 126; code++)); do
    printf -v hex '%02x' "${code}"
    printf -v char '%b' "\\x${hex}"
    if [[ "${char}" =~ ${allowed} ]]; then
      continue
    fi
    line="${template%%CHAR*}${char}${template#*CHAR}"
    refuse "character 0x${hex} ${place}" "${line}"
  done
}

main() {
  local stage lines value root
  [[ -f Makefile && -f tools/Dockerfile ]] || die "run from the repository root, with Makefile and tools/Dockerfile"
  if [[ "${1:-}" != "--sandboxed" ]]; then
    exec ./scripts/run-sandboxed.sh bash scripts/test-tool-images.sh --sandboxed
  fi
  # The sandbox has the tree at /src.
  root="$(pwd)"
  [[ "${root}" == "/src" || ("${GITHUB_ACTIONS:-}" == "true" && "${RUNNER_ENVIRONMENT:-}" == "github-hosted") ]] ||
    die "these cases run only through scripts/run-sandboxed.sh"
  WORK_DIR="$(mktemp -d)"
  trap cleanup EXIT
  cp Makefile "${WORK_DIR}/Makefile"
  # $(info) prints the values without a shell, so a fixture that a weakened
  # rule lets through can never run as a command in this test.
  # shellcheck disable=SC2016 # reason: the $(...) are make variables for the probe, not shell
  printf '%s\n' '$(info $(GOLANGCI_LINT_IMAGE) $(ACTIONLINT_IMAGE) $(YQ_IMAGE) $(SHELLCHECK_IMAGE) $(GORELEASER_IMAGE) $(MISSPELL_IMAGE))' 'probe: ;' >"${WORK_DIR}/probe.mk"

  accept "one valid line" "mikefarah/yq:4.54.3" "FROM mikefarah/yq:4.54.3 AS yq"
  accept "a tag with a v" "mikefarah/yq:v4.54.3" "FROM mikefarah/yq:v4.54.3 AS yq"
  accept "a registry in the name" "ghcr.io/org/yq:1.2.3" "FROM ghcr.io/org/yq:1.2.3 AS yq"
  accept "a one character tag" "mikefarah/yq:4" "FROM mikefarah/yq:4 AS yq"
  accept "a tag with a v and one digit" "mikefarah/yq:v4" "FROM mikefarah/yq:v4 AS yq"
  accept "a tag with letters, dashes, dots and underscores after the digit" "mikefarah/yq:4.54.3-rc.1_Alpine" "FROM mikefarah/yq:4.54.3-rc.1_Alpine AS yq"
  accept "tabs between the fields" "mikefarah/yq:4.54.3" $'FROM\tmikefarah/yq:4.54.3\tAS\tyq'
  accept "a comment and a blank line around it" "mikefarah/yq:4.54.3" \
    "# FROM evil/yq:9 AS yq" "" "FROM mikefarah/yq:4.54.3 AS yq" ""

  refuse "no line for the stage"
  refuse "two valid lines" "FROM mikefarah/yq:4.54.3 AS yq" "FROM mikefarah/yq:4.54.4 AS yq"
  refuse "a valid line and a digest line" "FROM mikefarah/yq:4.54.3 AS yq" "FROM mikefarah/yq:4.54.3@sha256:${SHA} AS yq"
  refuse "a valid line and a platform line" "FROM mikefarah/yq:4.54.3 AS yq" "FROM --platform=linux/amd64 mikefarah/yq:4.54.3 AS yq"
  refuse "a valid line and one with a semicolon" "FROM mikefarah/yq:4.54.3 AS yq" "FROM mikefarah/yq:4.54.4;id AS yq"
  refuse "only a semicolon in the tag" "FROM mikefarah/yq:4.54.3;id AS yq"
  # The tag and the name are also tried with every printable character
  # outside what the rule allows there (the loops below), so a widened
  # character class fails whichever single character it adds. The named
  # cases that follow show the dangerous ones by name; those whose
  # metacharacter comes first in the tag pin the first-character rule.
  # shellcheck disable=SC2016 # reason: the lines hold shell syntax that must stay literal
  {
    refuse "a command substitution at the start of the tag" 'FROM mikefarah/yq:$(id) AS yq'
    refuse "a backtick at the start of the tag" 'FROM mikefarah/yq:`id` AS yq'
    refuse "a variable at the start of the tag" 'FROM mikefarah/yq:$x AS yq'
    refuse "a variable after a valid tag start" 'FROM mikefarah/yq:4.54.3$x AS yq'
    refuse "a name that ends in a digit and has no tag" 'FROM mikefarah/yq4 AS yq'
    refuse "a command substitution after a valid tag start" 'FROM mikefarah/yq:4.54.3$(id) AS yq'
    refuse "a backtick after a valid tag start" 'FROM mikefarah/yq:4.54.3`id` AS yq'
    refuse "a pipe after a valid tag start" 'FROM mikefarah/yq:4.54.3|id AS yq'
    refuse "an ampersand after a valid tag start" 'FROM mikefarah/yq:4.54.3&id AS yq'
    refuse "a redirect after a valid tag start" 'FROM mikefarah/yq:4.54.3>x AS yq'
    refuse "a glob after a valid tag start" 'FROM mikefarah/yq:4.54.3* AS yq'
    refuse "a question mark after a valid tag start" 'FROM mikefarah/yq:4.54.3? AS yq'
    refuse "an at sign in the tag" 'FROM mikefarah/yq:4.54.3@x AS yq'
    refuse "a second colon in the tag" 'FROM mikefarah/yq:4.54.3:x AS yq'
    refuse "a command substitution in the name" 'FROM mikefarah/y$(id)q:4.54.3 AS yq'
    refuse "a semicolon in the name" 'FROM mikefarah/y;q:4.54.3 AS yq'
    refuse "a backtick in the name" 'FROM mikefarah/y`id`q:4.54.3 AS yq'
    refuse "a plus sign in the name" 'FROM mikefarah/y+q:4.54.3 AS yq'
    refuse "an upper case letter after the first character of the name" 'FROM mikefarah/Yq:4.54.3 AS yq'
    refuse "a colon in the name before the tag" 'FROM mike:farah/yq:4.54.3 AS yq'
  }
  refuse "no tag" "FROM mikefarah/yq AS yq"
  refuse "the tag latest" "FROM mikefarah/yq:latest AS yq"
  refuse "a tag that is an option" "FROM mikefarah/yq:--privileged AS yq"
  refuse "an image that is an option" "FROM -x:1 AS yq"
  refuse "an upper case name" "FROM Mikefarah/yq:4.54.3 AS yq"
  refuse "a digest instead of a tag" "FROM mikefarah/yq@sha256:${SHA} AS yq"
  refuse "a platform flag" "FROM --platform=linux/amd64 mikefarah/yq:4.54.3 AS yq"
  refuse "a tag that is only v" "FROM mikefarah/yq:v AS yq"
  refuse "a tag that starts with a dot" "FROM mikefarah/yq:.4 AS yq"
  refuse "AS in lower case" "FROM mikefarah/yq:4.54.3 as yq"
  refuse "FROM in lower case" "from mikefarah/yq:4.54.3 AS yq"
  refuse "an indented line" "  FROM mikefarah/yq:4.54.3 AS yq"
  refuse "a carriage return at the end" $'FROM mikefarah/yq:4.54.3 AS yq\r'
  refuse "a field after the stage name" "FROM mikefarah/yq:4.54.3 AS yq extra"
  refuse "a field between the image and AS" "FROM mikefarah/yq:4.54.3 extra AS yq"
  refuse "a stage name that only starts like the stage" "FROM mikefarah/yq:4.54.3 AS yq-old"

  # CHAR marks where the character goes. The first-character class of the tag
  # is v or a digit, of the name a lower case letter or a digit.
  refuse_characters "as the first character of the name" '^[a-z0-9]$' 'FROM CHARmikefarah/yq:4.54.3 AS yq'
  refuse_characters "inside the name" '^[a-z0-9._/-]$' 'FROM mikefarah/yCHARq:4.54.3 AS yq'
  refuse_characters "at the end of the name" '^[a-z0-9._/-]$' 'FROM mikefarah/yqCHAR:4.54.3 AS yq'
  refuse_characters "in place of the colon" '^:$' 'FROM mikefarah/yqCHAR4.54.3 AS yq'
  refuse_characters "as the first character of the tag" '^[v0-9]$' 'FROM mikefarah/yq:CHAR4.54.3 AS yq'
  refuse_characters "after the v of the tag" '^[0-9]$' 'FROM mikefarah/yq:vCHAR4.54.3 AS yq'
  refuse_characters "after a valid tag start" '^[A-Za-z0-9._-]$' 'FROM mikefarah/yq:4.54.3CHAR AS yq'

  # Every stage the Makefile asks for must exist in the fixture, and a
  # missing one must stop make by naming that stage.
  for stage in "${STAGES[@]}"; do
    write_dockerfile "${stage}"
    probe
    if [[ "${PROBE_RC}" -ne 0 && "${PROBE_OUT}" == *"has no valid FROM line for the stage ${stage}."* ]]; then pass; else fail "refusing case: the stage ${stage} is missing"; fi
  done

  rm -f "${WORK_DIR}/tools/Dockerfile"
  probe
  if [[ "${PROBE_RC}" -ne 0 && "${PROBE_OUT}" == *"has no valid FROM line for the stage "* ]]; then pass; else fail "refusing case: no tools/Dockerfile"; fi

  # The repository's own file: six images, each a repository:tag.
  cp tools/Dockerfile "${WORK_DIR}/tools/Dockerfile"
  probe
  read -r -a lines <<<"${PROBE_OUT}"
  if [[ "${PROBE_RC}" -eq 0 && "${#lines[@]}" -eq 6 ]]; then
    for value in "${lines[@]}"; do
      if [[ "${value}" =~ ^[a-z0-9][a-z0-9._/-]*:v?[0-9][A-Za-z0-9._-]*$ ]]; then pass; else fail "the repository's tools/Dockerfile holds '${value}'"; fi
    done
  else
    fail "the repository's tools/Dockerfile does not resolve six images"
  fi

  if ((FAILED > 0)); then
    die "${FAILED} of ${CASES} tool image cases failed"
  fi
  log "all ${CASES} tool image cases passed"
}

main "$@"
