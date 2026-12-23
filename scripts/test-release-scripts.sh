#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Tests the guards of the release scripts, in both directions: each case
# that must pass passes, and each case that must be refused is refused with
# the message of the guard meant to refuse it, so a refusal for another
# reason fails the test too.
#
# - scripts/release-tag.sh against a throwaway repository: release versions
#   on main pass and report their outputs; moving and malformed tags, tags
#   off main, a tag that moved, a checkout elsewhere, a shallow checkout, a
#   missing origin/main and a history git cannot read are refused, and a tag
#   name holding shell syntax runs nothing.
# - its check of action.yml (scripts/action-version.sh): a tag whose
#   action.yml installs another version, a commit without action.yml and
#   version defaults in other layouts are refused, and the repository's own
#   action.yml passes at its own version.
# - scripts/check-release-dist.sh against made-up release files.
# - scripts/publish-release.sh against a stand-in for gh that records its
#   arguments.
# - scripts/check-workflow-expressions.sh against made-up workflows.
# - scripts/check-release-workflow.sh against copies of
#   .github/workflows/release.yml, each changed in one place.
# - scripts/check-release-binary.sh against copies of a snapshot build with a
#   binary that reports the wrong version, an archive of each target with an
#   extra file, and archives holding a symlink.
#
# The cases of the scripts that start no container run in the sandbox of
# scripts/run-sandboxed.sh, where this script starts itself again with
# --sandboxed: no network and no gh login is there should a case of
# publish-release.sh miss its stand-in.
#
# Usage: scripts/test-release-scripts.sh DIST VERSION IMAGE YQ_IMAGE
#   DIST      GoReleaser's dist of a snapshot build that passed
#             check-release-dist.sh and check-release-binary.sh
#   VERSION   the version in its file names
#   IMAGE     the image check-release-binary.sh runs the binary in
#   YQ_IMAGE  the image check-release-workflow.sh parses the workflow with
#
# Run by make release-check from the repository root. Requires: bash 4.4+, git
# 2.32+, docker (daemon running), what run-sandboxed.sh requires, jq, tar,
# zip, unzip, sha256sum, mktemp and sort.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'test-release-scripts: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
export LC_ALL=C
# The test repository must not pick up the user's git configuration (signing,
# hooks, templates).
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null

SCRIPTS_DIR=""
WORK_DIR=""
FAILURES=0
CASES=0
RUN_STATUS=0
RUN_OUTPUT=""
WORKFLOW_FILE=""

log() {
  printf 'test-release-scripts: %s\n' "$*" >&2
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

fail() {
  log "FAIL $*"
  FAILURES=$((FAILURES + 1))
}

# Runs a command in a directory, keeping its exit status and its output.
run_in() {
  local dir="${1}"
  shift
  CASES=$((CASES + 1))
  RUN_STATUS=0
  RUN_OUTPUT="$(cd "${dir}" && "$@" 2>&1)" || RUN_STATUS=$?
}

# expect_ok NAME DIR COMMAND...
expect_ok() {
  local name="${1}"
  shift
  run_in "$@"
  if [[ "${RUN_STATUS}" -ne 0 ]]; then
    fail "${name}: exited ${RUN_STATUS}, expected success: ${RUN_OUTPUT}"
  fi
}

# expect_refused NAME MESSAGE DIR COMMAND...
expect_refused() {
  local name="${1}" message="${2}"
  shift 2
  run_in "$@"
  if [[ "${RUN_STATUS}" -eq 0 ]]; then
    fail "${name}: passed, expected a refusal saying '${message}': ${RUN_OUTPUT}"
  elif [[ "${RUN_OUTPUT}" != *"${message}"* ]]; then
    fail "${name}: refused, but not with '${message}': ${RUN_OUTPUT}"
  fi
}

expect_output() {
  local name="${1}" want="${2}"
  if [[ "${RUN_OUTPUT}" != *"${want}"* ]]; then
    fail "${name}: output lacks '${want}': ${RUN_OUTPUT}"
  fi
}

git_in() {
  git -C "${1}" -c user.name=test -c user.email=test@example.com \
    -c commit.gpgsign=false -c tag.gpgsign=false "${@:2}"
}

# --- release-tag.sh ---------------------------------------------------------

# action_yml VERSION_LINES...: an action.yml whose version input holds these
# lines after its description.
action_yml() {
  printf '%s\n' 'name: test' 'description: test' 'inputs:' '  version:' '    description: The release.' "$@" \
    '  other:' '    description: Another input.' 'runs:' '  using: composite' '  steps: []'
}

# commit_action REPO MESSAGE VERSION_LINES...: commits an action.yml with
# these version lines on the checked-out branch.
commit_action() {
  local repo="${1}" message="${2}"
  shift 2
  action_yml "$@" >"${repo}/action.yml"
  git_in "${repo}" add action.yml
  git_in "${repo}" commit -q -m "${message}"
}

# Every release tag on main sits on a commit whose action.yml installs it.
make_tag_repo() {
  local repo="${1}"
  git init -q -b main "${repo}"
  commit_action "${repo}" one "    default: '0.1.0'"
  git_in "${repo}" tag -a v0.1.0 -m v0.1.0
  git_in "${repo}" tag v1
  git_in "${repo}" checkout -q -b side
  commit_action "${repo}" side "    default: '0.2.0'"
  git_in "${repo}" tag -a v0.2.0 -m v0.2.0
  git_in "${repo}" tag v0.2.1
  git_in "${repo}" checkout -q main
  commit_action "${repo}" rc "    default: '0.1.1-rc.1'"
  git_in "${repo}" tag v0.1.1-rc.1
  commit_action "${repo}" alpha "    default: '0.1.1-alpha.1'"
  git_in "${repo}" tag v0.1.1-alpha.1
  commit_action "${repo}" beta "    default: '0.1.1-beta.1'"
  git_in "${repo}" tag -a v0.1.1-beta.1 -m v0.1.1-beta.1
  git_in "${repo}" update-ref refs/remotes/origin/main HEAD
}

# action_case REPO TAG VERSION_LINES...: commits an action.yml with these
# version lines on main, moves origin/main to it and tags it TAG.
action_case() {
  local repo="${1}" tag="${2}"
  shift 2
  git_in "${repo}" checkout -q main
  commit_action "${repo}" "${tag}" "$@"
  git_in "${repo}" update-ref refs/remotes/origin/main HEAD
  git_in "${repo}" tag "${tag}"
}

test_action_version() {
  local repo="${WORK_DIR}/repo" refused="could not read the version input's default" real
  local check="${SCRIPTS_DIR}/action-version.sh"

  action_case "${repo}" v0.3.0 "    default: '0.2.0'"
  expect_refused "a tag whose action.yml installs another version" "action.yml installs 0.2.0 by default, not 0.3.0" \
    "${repo}" tag_run "${repo}" v0.3.0
  action_case "${repo}" v0.3.1 "    default: '0.3.10'"
  expect_refused "a default that only starts with the version" "installs 0.3.10 by default, not 0.3.1" \
    "${repo}" tag_run "${repo}" v0.3.1
  action_case "${repo}" v0.3.2-rc.1 "    default: '0.3.2'"
  expect_refused "a pre-release tag whose default is the release" "installs 0.3.2 by default, not 0.3.2-rc.1" \
    "${repo}" tag_run "${repo}" v0.3.2-rc.1
  action_case "${repo}" v0.4.0 "    default: 'v0.4.0'"
  expect_refused "a default with a v" "${refused}" "${repo}" tag_run "${repo}" v0.4.0
  action_case "${repo}" v0.4.1 '    default: "0.4.1"'
  expect_refused "a double-quoted default" "${refused}" "${repo}" tag_run "${repo}" v0.4.1
  action_case "${repo}" v0.4.2 "    default: 0.4.2"
  expect_refused "an unquoted default" "${refused}" "${repo}" tag_run "${repo}" v0.4.2
  action_case "${repo}" v0.4.3 "    default: '0.4.3'" "    default: '0.4.3'"
  expect_refused "two default lines" "${refused}" "${repo}" tag_run "${repo}" v0.4.3
  action_case "${repo}" v0.4.4 "    required: false"
  expect_refused "no default" "${refused}" "${repo}" tag_run "${repo}" v0.4.4
  action_case "${repo}" v0.4.5 "    default: '0.4.5' # the release"
  expect_refused "a comment after the default" "${refused}" "${repo}" tag_run "${repo}" v0.4.5
  # The default of another input does not count for the version input.
  printf '%s\n' 'name: test' 'inputs:' '  other:' "    default: '0.4.6'" >"${repo}/action.yml"
  git_in "${repo}" commit -q -am other-default
  git_in "${repo}" update-ref refs/remotes/origin/main HEAD
  git_in "${repo}" tag v0.4.6
  expect_refused "a default under another input" "${refused}" "${repo}" tag_run "${repo}" v0.4.6
  git_in "${repo}" rm -q action.yml
  git_in "${repo}" commit -q -m no-action
  git_in "${repo}" update-ref refs/remotes/origin/main HEAD
  git_in "${repo}" tag v0.5.0
  expect_refused "a commit without action.yml" "has no action.yml" "${repo}" tag_run "${repo}" v0.5.0

  # The repository's own action.yml, read the way the release reads it.
  run_in "${WORK_DIR}" "${check}" <"${SCRIPTS_DIR}/../action.yml"
  real="${RUN_OUTPUT}"
  if [[ "${RUN_STATUS}" -ne 0 || ! "${real}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    fail "the repository's action.yml: action-version.sh gave ${RUN_STATUS}: ${real}"
  fi
  cp "${SCRIPTS_DIR}/../action.yml" "${repo}/action.yml"
  git_in "${repo}" add action.yml
  git_in "${repo}" commit -q -m real
  git_in "${repo}" update-ref refs/remotes/origin/main HEAD
  # -f: the version may already name a tag of the cases above.
  git_in "${repo}" tag -f "v${real}" >/dev/null
  expect_ok "the repository's action.yml at its own version" "${repo}" tag_run "${repo}" "v${real}"
  expect_output "the repository's action.yml at its own version" "version=${real}"
  git_in "${repo}" tag v0.1.0-rc.9
  expect_refused "the repository's action.yml at another version" "installs ${real} by default" \
    "${repo}" tag_run "${repo}" v0.1.0-rc.9
  expect_refused "an argument to action-version.sh" "usage:" "${WORK_DIR}" "${check}" action.yml
}

# tag_run REPO TAG [RUN_SHA] [OUTPUT_FILE]: checks out the tag and runs
# release-tag.sh as the workflow would, for a run started by that tag.
tag_run() {
  local repo="${1}" tag="${2}" sha="${3:-}" outputs="${4:-}"
  git_in "${repo}" checkout -q --detach "refs/tags/${tag}^{commit}"
  if [[ -z "${sha}" ]]; then
    sha="$(git_in "${repo}" rev-parse "refs/tags/${tag}^{commit}")"
  fi
  env GITHUB_REF="refs/tags/${tag}" GITHUB_SHA="${sha}" GITHUB_OUTPUT="${outputs}" "${SCRIPTS_DIR}/release-tag.sh"
}

test_release_tag() {
  local repo="${WORK_DIR}/repo" shallow="${WORK_DIR}/shallow" broken="${WORK_DIR}/broken"
  local outputs="${WORK_DIR}/github-output" name side_commit main_commit first_commit lost content
  local refused_name='is not a release version'
  make_tag_repo "${repo}"
  main_commit="$(git_in "${repo}" rev-parse main)"
  side_commit="$(git_in "${repo}" rev-parse side)"
  first_commit="$(git_in "${repo}" rev-parse 'v0.1.0^{commit}')"

  expect_ok "annotated tag on main" "${repo}" tag_run "${repo}" v0.1.0
  expect_output "annotated tag on main" $'tag=v0.1.0\nversion=0.1.0'
  expect_ok "lightweight pre-release tag on main" "${repo}" tag_run "${repo}" v0.1.1-rc.1
  expect_output "lightweight pre-release tag on main" $'tag=v0.1.1-rc.1\nversion=0.1.1-rc.1'
  expect_ok "alpha pre-release tag on main" "${repo}" tag_run "${repo}" v0.1.1-alpha.1
  expect_output "alpha pre-release tag on main" $'tag=v0.1.1-alpha.1\nversion=0.1.1-alpha.1'
  expect_ok "beta pre-release tag on main" "${repo}" tag_run "${repo}" v0.1.1-beta.1
  expect_output "beta pre-release tag on main" $'tag=v0.1.1-beta.1\nversion=0.1.1-beta.1'

  # The workflow reads the outputs from the file GITHUB_OUTPUT names, which
  # earlier steps may have written to, so they are appended and not printed.
  printf 'earlier=kept\n' >"${outputs}"
  expect_ok "outputs to GITHUB_OUTPUT" "${repo}" tag_run "${repo}" v0.1.0 "" "${outputs}"
  # The x keeps the trailing newlines the substitution would strip.
  content="$(
    cat -- "${outputs}"
    printf x
  )"
  content="${content%x}"
  if [[ "${content}" != $'earlier=kept\ntag=v0.1.0\nversion=0.1.0\n' ]]; then
    fail "outputs to GITHUB_OUTPUT: the file holds ${content@Q}"
  fi
  if [[ "${RUN_OUTPUT}" == *"tag="* ]]; then
    fail "outputs to GITHUB_OUTPUT: printed them as well: ${RUN_OUTPUT}"
  fi

  expect_refused "annotated tag off main" "is not on origin/main" "${repo}" tag_run "${repo}" v0.2.0
  expect_refused "lightweight tag off main" "is not on origin/main" "${repo}" tag_run "${repo}" v0.2.1
  expect_refused "moving major tag" "${refused_name}" "${repo}" tag_run "${repo}" v1
  # Malformed versions, an unknown pre-release kind, and a version with
  # something before or after it.
  for name in v1.2 v01.2.3 v1.2.3+build.1 v1.2.3-foo.1 v1.2.3-pre.1 v1.2.3-rc.0 v1.2.3-rc V1.2.3 v1.2.3.4 \
    xv1.2.3 'v1.0.0;x;v1.2.3' v1.2.3x v1.2.3-rc.1x 'v1.2.3-rc.1;x'; do
    git_in "${repo}" tag "${name}" main
    expect_refused "tag ${name}" "${refused_name}" "${repo}" tag_run "${repo}" "${name}"
  done
  # git refuses a newline in a tag name, but the ref comes from the
  # environment, so the script must refuse one itself.
  expect_refused "tag name with a trailing newline" "${refused_name}" "${repo}" \
    env GITHUB_REF=$'refs/tags/v0.1.0\n' GITHUB_SHA="${main_commit}" GITHUB_OUTPUT= "${SCRIPTS_DIR}/release-tag.sh"
  expect_refused "tag name with an embedded newline" "${refused_name}" "${repo}" \
    env GITHUB_REF=$'refs/tags/x\nv0.1.0' GITHUB_SHA="${main_commit}" GITHUB_OUTPUT= "${SCRIPTS_DIR}/release-tag.sh"
  # shellcheck disable=SC2016 # reason: the tag names hold shell syntax that must stay literal
  for name in 'v1.0.0;touch${IFS}PWNED' 'v1.0.0$(touch${IFS}PWNED)' 'v1.0.0`touch${IFS}PWNED`' 'v1.0.0-rc.1&&touch${IFS}PWNED'; do
    git_in "${repo}" tag "${name}" main
    expect_refused "tag ${name}" "${refused_name}" "${repo}" tag_run "${repo}" "${name}"
  done
  if [[ -e "${repo}/PWNED" ]]; then
    fail "a tag name ran a command"
  fi

  expect_refused "branch ref" "was not started by a tag" "${repo}" \
    env GITHUB_REF=refs/heads/main GITHUB_SHA="${main_commit}" GITHUB_OUTPUT= "${SCRIPTS_DIR}/release-tag.sh"
  expect_refused "tag moved after the run started" "the tag moved" "${repo}" tag_run "${repo}" v0.1.0 "${side_commit}"
  git_in "${repo}" checkout -q --detach side
  expect_refused "checkout not at the tag" "the checkout is at" "${repo}" \
    env GITHUB_REF=refs/tags/v0.1.0 GITHUB_SHA="${first_commit}" GITHUB_OUTPUT= "${SCRIPTS_DIR}/release-tag.sh"
  git_in "${repo}" update-ref -d refs/remotes/origin/main
  expect_refused "origin/main not fetched" "was not fetched" "${repo}" tag_run "${repo}" v0.1.0
  git_in "${repo}" update-ref refs/remotes/origin/main "${main_commit}"

  git clone -q --depth 1 --branch v0.1.0 "file://${repo}" "${shallow}" 2>/dev/null # reason: clone warns about the detached tag checkout
  git_in "${shallow}" update-ref refs/remotes/origin/main HEAD
  expect_refused "shallow checkout" "the checkout is shallow" "${shallow}" tag_run "${shallow}" v0.1.0

  # Without the middle commit's object git cannot walk from main to the tag,
  # and merge-base fails with a status other than 1 (not an ancestor).
  git init -q -b main "${broken}"
  git_in "${broken}" commit -q --allow-empty -m one
  git_in "${broken}" tag v0.3.0
  git_in "${broken}" commit -q --allow-empty -m two
  lost="$(git_in "${broken}" rev-parse HEAD)"
  git_in "${broken}" commit -q --allow-empty -m three
  git_in "${broken}" update-ref refs/remotes/origin/main HEAD
  rm -f "${broken}/.git/objects/${lost:0:2}/${lost:2}"
  expect_refused "history git cannot read" "git merge-base failed with status" "${broken}" tag_run "${broken}" v0.3.0
}

# --- check-release-dist.sh --------------------------------------------------

readonly TARGETS=(darwin_amd64.tar.gz darwin_arm64.tar.gz linux_amd64.tar.gz linux_arm64.tar.gz windows_amd64.zip windows_arm64.zip)

# make_dist DIR VERSION: made-up release files with a correct checksums file.
make_dist() {
  local dir="${1}" version="${2}" target
  mkdir -p "${dir}"
  for target in "${TARGETS[@]}"; do
    printf 'archive %s\n' "${target}" >"${dir}/stateradar_${version}_${target}"
  done
  (cd "${dir}" && sha256sum stateradar_"${version}"_*_*.* >"stateradar_${version}_checksums.txt")
}

# dist_case NAME: a fresh copy of the good files to break.
dist_case() {
  local dir="${WORK_DIR}/dist-${1}"
  cp -R "${WORK_DIR}/dist-ok" "${dir}"
  printf '%s\n' "${dir}"
}

test_check_dist() {
  local version="1.2.3" sums="stateradar_1.2.3_checksums.txt" dir check line
  check="${SCRIPTS_DIR}/check-release-dist.sh"
  make_dist "${WORK_DIR}/dist-ok" "${version}"
  expect_ok "complete release files" "${WORK_DIR}" "${check}" "${WORK_DIR}/dist-ok" "${version}"

  expect_refused "another version" "is missing or not a regular file" "${WORK_DIR}" "${check}" "${WORK_DIR}/dist-ok" 1.2.4

  dir="$(dist_case missing)"
  rm "${dir}/stateradar_1.2.3_linux_arm64.tar.gz"
  expect_refused "a missing archive" "linux_arm64.tar.gz is missing or not a regular file" "${WORK_DIR}" "${check}" "${dir}" "${version}"

  dir="$(dist_case symlink)"
  mv "${dir}/stateradar_1.2.3_darwin_amd64.tar.gz" "${dir}/elsewhere"
  ln -s elsewhere "${dir}/stateradar_1.2.3_darwin_amd64.tar.gz"
  expect_refused "an archive that is a symlink" "darwin_amd64.tar.gz is missing or not a regular file" "${WORK_DIR}" "${check}" "${dir}" "${version}"

  dir="$(dist_case extra)"
  printf 'extra\n' >"${dir}/stateradar_1.2.3_linux_386.tar.gz"
  expect_refused "an extra file" "found the files" "${WORK_DIR}" "${check}" "${dir}" "${version}"

  dir="$(dist_case extra-symlink)"
  ln -s nowhere "${dir}/stateradar_1.2.3_extra"
  expect_refused "an extra symlink that points nowhere" "found the files" "${WORK_DIR}" "${check}" "${dir}" "${version}"

  expect_refused "a directory that does not exist" "is not a directory" "${WORK_DIR}" "${check}" "${WORK_DIR}/dist-nowhere" "${version}"
  expect_refused "no version argument" "usage:" "${WORK_DIR}" "${check}" "${WORK_DIR}/dist-ok"
  expect_refused "an argument too many" "usage:" "${WORK_DIR}" "${check}" "${WORK_DIR}/dist-ok" "${version}" more

  dir="$(dist_case unlisted)"
  grep -v windows_arm64 "${dir}/${sums}" >"${dir}/sums.tmp"
  mv "${dir}/sums.tmp" "${dir}/${sums}"
  expect_refused "an archive the checksums file does not list" "${sums} lists" "${WORK_DIR}" "${check}" "${dir}" "${version}"

  dir="$(dist_case listed-twice)"
  line="$(grep linux_amd64 "${dir}/${sums}")"
  printf '%s\n' "${line}" >>"${dir}/${sums}"
  expect_refused "an archive listed twice" "${sums} lists" "${WORK_DIR}" "${check}" "${dir}" "${version}"

  dir="$(dist_case tampered)"
  printf 'changed\n' >>"${dir}/stateradar_1.2.3_windows_amd64.zip"
  expect_refused "an archive that does not match its checksum" "does not match" "${WORK_DIR}" "${check}" "${dir}" "${version}"

  dir="$(dist_case malformed)"
  printf '%s stateradar_1.2.3_linux_amd64.tar.gz\n' "${version}" >>"${dir}/${sums}"
  expect_refused "a malformed checksums line" "not a sha256 and an archive name" "${WORK_DIR}" "${check}" "${dir}" "${version}"

  # The linux_amd64 line rewritten in one way each. sha256sum accepts the
  # uppercase hash and the single space, and with --strict refuses the
  # others, so these cases show the line check refusing each by itself.
  line="$(grep linux_amd64 "${WORK_DIR}/dist-ok/${sums}")"
  local hash="${line%% *}" archive="stateradar_1.2.3_linux_amd64.tar.gz" variant label
  local -a variants=(
    "text before the hash|x${hash}  ${archive}"
    "a short hash|${hash:0:63}  ${archive}"
    "text after the name|${hash}  ${archive} more"
    "an uppercase hash|${hash^^}  ${archive}"
    "one space before the name|${hash} ${archive}"
    "another file name|${hash}  README.md"
  )
  for variant in "${variants[@]}"; do
    label="${variant%%|*}"
    dir="$(dist_case "line-${label// /-}")"
    grep -v linux_amd64 "${WORK_DIR}/dist-ok/${sums}" >"${dir}/${sums}"
    printf '%s\n' "${variant#*|}" >>"${dir}/${sums}"
    expect_refused "a checksums line with ${label}" "not a sha256 and an archive name" "${WORK_DIR}" "${check}" "${dir}" "${version}"
  done

  # bash's read drops a NUL byte, so the line check sees the whole hash, while
  # sha256sum stops the hash at the NUL and, without --strict, skips the line
  # as malformed and passes the file. The archive differs too, so only
  # --strict stands between it and a pass.
  dir="$(dist_case line-nul)"
  grep -v linux_amd64 "${WORK_DIR}/dist-ok/${sums}" >"${dir}/${sums}"
  printf '%s\0%s  %s\n' "${hash:0:32}" "${hash:32}" "${archive}" >>"${dir}/${sums}"
  printf 'changed\n' >>"${dir}/${archive}"
  expect_refused "a checksums line with a NUL byte in the hash" "an archive does not match" "${WORK_DIR}" "${check}" "${dir}" "${version}"
}

# --- publish-release.sh -----------------------------------------------------

# A stand-in for gh: it answers the calls publish-release.sh makes from FAKE_*
# variables and appends each call, with its arguments, to FAKE_LOG. Tag
# objects are named tN; tN points at t(N+1) while N is below FAKE_CHAIN, and
# then at the commit FAKE_TAG_TARGET.
write_fake_gh() {
  local bin="${1}"
  mkdir -p "${bin}"
  cat >"${bin}/gh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >>"${FAKE_LOG}"
case "${1} ${2}" in
  "api repos/o/r/git/ref/tags/"*)
    if [[ -n "${FAKE_REF_ERROR}" ]]; then
      printf '%s\n' "${FAKE_REF_ERROR}" >&2
      exit 1
    fi
    printf '%s\n' "${FAKE_REF_OBJECT}"
    ;;
  "api repos/o/r/git/tags/"*)
    if [[ -n "${FAKE_TAG_OBJECT_ERROR}" ]]; then
      printf '%s\n' "${FAKE_TAG_OBJECT_ERROR}" >&2
      exit 1
    fi
    level="${2##*/t}"
    if ((level < FAKE_CHAIN)); then
      printf 'tag t%s\n' "$((level + 1))"
    else
      printf 'commit %s\n' "${FAKE_TAG_TARGET}"
    fi
    ;;
  "release create") ;;
  "release edit") ;;
  "release view")
    if [[ "$*" == *isDraft* ]]; then
      if [[ -n "${FAKE_VIEW_ERROR}" ]]; then
        printf '%s\n' "${FAKE_VIEW_ERROR}" >&2
        exit 1
      fi
      if [[ -n "${FAKE_EXISTING}" ]]; then
        printf '%s\n' "${FAKE_EXISTING}"
        exit 0
      fi
      printf 'release not found\n' >&2
      exit 1
    fi
    listing=()
    for file in "${FAKE_DIR}"/stateradar_*; do
      sum="$(sha256sum "${file}")"
      if [[ "${file}" == *linux_amd64* && -n "${FAKE_TAMPER}" ]]; then
        sum="0000${sum:4}"
      fi
      listing+=("${file##*/} sha256:${sum%% *}")
    done
    case "${FAKE_ASSETS}" in
      sorted) printf '%s\n' "${listing[@]}" ;;
      # GitHub's order is not the glob's: the script must sort.
      reversed) for ((i = ${#listing[@]} - 1; i >= 0; i--)); do printf '%s\n' "${listing[i]}"; done ;;
      # The digests of two assets exchanged, the names kept.
      swapped)
        first="${listing[1]#* }"
        listing[1]="${listing[1]%% *} ${listing[2]#* }"
        listing[2]="${listing[2]%% *} ${first}"
        printf '%s\n' "${listing[@]}"
        ;;
      error)
        printf 'HTTP 502: Bad Gateway\n' >&2
        exit 1
        ;;
      *) exit 8 ;;
    esac
    ;;
  *)
    printf 'unexpected gh call: %s\n' "$*" >&2
    exit 9
    ;;
esac
FAKE
  chmod +x "${bin}/gh"
}

# publish_run NAME REF_OBJECT TAG_TARGET [EXISTING] [TAMPER]
# PUBLISH_TAG, PUBLISH_DIR, PUBLISH_CHAIN, PUBLISH_ASSETS, PUBLISH_VIEW_ERROR,
# PUBLISH_REF_ERROR and PUBLISH_TAG_OBJECT_ERROR, set for one call, change the
# tag, the directory of the files, the depth of the tag chain, the order of
# the assets gh lists, and the errors gh gives.
publish_run() {
  local name="${1}" dir="${PUBLISH_DIR:-${WORK_DIR}/dist-ok}"
  env PATH="${WORK_DIR}/bin:${PATH}" FAKE_LOG="${WORK_DIR}/gh-${name}.log" FAKE_DIR="${dir}" \
    FAKE_REF_OBJECT="${2}" FAKE_TAG_TARGET="${3}" FAKE_EXISTING="${4:-}" FAKE_TAMPER="${5:-}" \
    FAKE_CHAIN="${PUBLISH_CHAIN:-1}" FAKE_ASSETS="${PUBLISH_ASSETS:-sorted}" \
    FAKE_VIEW_ERROR="${PUBLISH_VIEW_ERROR:-}" FAKE_REF_ERROR="${PUBLISH_REF_ERROR:-}" \
    FAKE_TAG_OBJECT_ERROR="${PUBLISH_TAG_OBJECT_ERROR:-}" RELEASE_TAG="${PUBLISH_TAG:-v1.2.3-rc.1}" \
    GITHUB_REPOSITORY=o/r GITHUB_SHA=builtsha GH_TOKEN=unused \
    "${SCRIPTS_DIR}/publish-release.sh" "${dir}"
}

# gh_log NAME: the calls the stand-in recorded for a run.
gh_log() {
  local file="${WORK_DIR}/gh-${1}.log"
  if [[ -f "${file}" ]]; then
    printf '%s\n' "$(<"${file}")"
  fi
}

expect_no_publish() {
  local name="${1}" calls
  calls="$(gh_log "${name}")"
  if [[ "${calls}" == *"release edit"* ]]; then
    fail "${name}: published the release"
  fi
}

expect_no_create() {
  local name="${1}" calls
  calls="$(gh_log "${name}")"
  if [[ "${calls}" == *"release create"* ]]; then
    fail "${name}: created a release"
  fi
}

# expect_create CASE NAME TAG FLAGS: the run created the draft of TAG with
# exactly these arguments, FLAGS being what follows the notes, and then
# published it.
expect_create() {
  local case_name="${1}" name="${2}" tag="${3}" flags="${4}" line want got="" calls
  local -a files
  files=("${WORK_DIR}/dist-ok"/stateradar_*)
  want="gh release create ${tag} ${files[*]} --repo o/r --verify-tag --draft --title ${tag}"
  want+=" --notes stateradar ${tag}, built from builtsha. How to install it and verify the files"
  want+=" (sha256sum and gh attestation verify): https://github.com/o/r/blob/${tag}/README.md#install${flags}"
  calls="$(gh_log "${name}")"
  while IFS= read -r line; do
    if [[ "${line}" == "gh release create "* ]]; then
      got="${line}"
    fi
  done <<<"${calls}"
  if [[ "${got}" != "${want}" ]]; then
    fail "${case_name}: created the release with '${got}', expected '${want}'"
  fi
  if [[ "${calls}" != *"gh release edit ${tag} --repo o/r --draft=false"* ]]; then
    fail "${case_name}: did not publish the draft: ${calls}"
  fi
}

test_publish() {
  local calls dir name
  local prerelease=" --prerelease --latest=false"
  write_fake_gh "${WORK_DIR}/bin"

  expect_ok "publish, annotated tag, pre-release" "${WORK_DIR}" publish_run annotated "tag t1" builtsha
  calls="$(gh_log annotated)"
  if [[ "${calls}" != *"--draft"*"--prerelease --latest=false"* || "${calls}" != *"release edit v1.2.3-rc.1 --repo o/r --draft=false"* ]]; then
    fail "publish, annotated tag, pre-release: expected a draft pre-release, then publishing: ${calls}"
  fi
  expect_create "publish, annotated tag, pre-release" annotated v1.2.3-rc.1 "${prerelease}"
  PUBLISH_TAG=v1.2.3 expect_ok "publish, lightweight tag, release" "${WORK_DIR}" publish_run lightweight "commit builtsha" unused
  calls="$(gh_log lightweight)"
  if [[ "${calls}" == *"--prerelease"* || "${calls}" != *"release edit"* ]]; then
    fail "publish, lightweight tag, release: expected a published release that is no pre-release: ${calls}"
  fi
  expect_create "publish, lightweight tag, release" lightweight v1.2.3 ""
  # The pre-release flags come from the tag alone.
  PUBLISH_TAG=v1.2.3-alpha.1 expect_ok "publish, alpha pre-release" "${WORK_DIR}" publish_run alpha "commit builtsha" unused
  expect_create "publish, alpha pre-release" alpha v1.2.3-alpha.1 "${prerelease}"
  PUBLISH_TAG=v1.2.3-beta.1 expect_ok "publish, beta pre-release" "${WORK_DIR}" publish_run beta "commit builtsha" unused
  expect_create "publish, beta pre-release" beta v1.2.3-beta.1 "${prerelease}"
  RELEASE_PRERELEASE=false expect_ok "publish, a RELEASE_PRERELEASE in the environment is ignored" "${WORK_DIR}" \
    publish_run stale-env "commit builtsha" unused
  expect_create "publish, a RELEASE_PRERELEASE in the environment is ignored" stale-env v1.2.3-rc.1 "${prerelease}"
  # GitHub lists the assets in an order of its own.
  PUBLISH_ASSETS=reversed expect_ok "publish, assets listed in another order" "${WORK_DIR}" publish_run reversed "commit builtsha" unused
  expect_create "publish, assets listed in another order" reversed v1.2.3-rc.1 "${prerelease}"
  # A commit reached through four tag objects is accepted, through five not.
  PUBLISH_CHAIN=4 expect_ok "publish, tag nested four levels" "${WORK_DIR}" publish_run nested-4 "tag t1" builtsha
  expect_create "publish, tag nested four levels" nested-4 v1.2.3-rc.1 "${prerelease}"
  PUBLISH_CHAIN=5 expect_refused "publish, tag nested five levels" "is nested more than 4 levels deep" \
    "${WORK_DIR}" publish_run nested-5 "tag t1" builtsha
  expect_no_create nested-5

  for name in 'v1.2.3;x' xv1.2.3 'refs/tags/v1.2.3' v1.2.3-rc.1x v01.2.3 v1.2.3-pre.1 v1.2.3-rc.0 v1 V1.2.3; do
    PUBLISH_TAG="${name}" expect_refused "publish, tag ${name}" "is not a release version" \
      "${WORK_DIR}" publish_run bad-tag "commit builtsha" unused
    calls="$(gh_log bad-tag)"
    if [[ -n "${calls}" ]]; then
      fail "publish, tag ${name}: called gh: ${calls}"
    fi
  done
  dir="$(dist_case six-files)"
  rm "${dir}/stateradar_1.2.3_darwin_arm64.tar.gz"
  PUBLISH_DIR="${dir}" expect_refused "publish, six files" "found 6 files" \
    "${WORK_DIR}" publish_run six-files "commit builtsha" unused
  expect_no_create six-files
  dir="$(dist_case eight-files)"
  printf 'extra\n' >"${dir}/stateradar_1.2.3_extra.txt"
  PUBLISH_DIR="${dir}" expect_refused "publish, eight files" "found 8 files" \
    "${WORK_DIR}" publish_run eight-files "commit builtsha" unused
  expect_no_create eight-files
  PUBLISH_VIEW_ERROR='HTTP 502: Bad Gateway' expect_refused "publish, release lookup fails" "could not tell whether release" \
    "${WORK_DIR}" publish_run lookup-fails "commit builtsha" unused
  expect_no_create lookup-fails
  PUBLISH_REF_ERROR='HTTP 502: Bad Gateway' expect_refused "publish, tag lookup fails" "could not read tag v1.2.3-rc.1" \
    "${WORK_DIR}" publish_run ref-fails "commit builtsha" unused
  expect_no_create ref-fails
  PUBLISH_TAG_OBJECT_ERROR='HTTP 502: Bad Gateway' expect_refused "publish, tag object lookup fails" "could not read tag object t1" \
    "${WORK_DIR}" publish_run tag-object-fails "tag t1" builtsha
  expect_no_create tag-object-fails
  expect_refused "publish, tag names a tree" "points at a tree, not a commit" \
    "${WORK_DIR}" publish_run tree "tree builtsha" unused
  expect_no_create tree

  expect_refused "publish, lightweight tag moved" "now names othersha" "${WORK_DIR}" publish_run moved "commit othersha" unused
  expect_no_publish moved
  expect_no_create moved
  expect_refused "publish, annotated tag moved" "now names othersha" "${WORK_DIR}" publish_run moved-annotated "tag t1" othersha
  expect_no_publish moved-annotated
  expect_no_create moved-annotated
  expect_refused "publish, release exists" "exists already" "${WORK_DIR}" publish_run existing "commit builtsha" unused true
  expect_no_publish existing
  expect_no_create existing
  expect_refused "publish, stored digest differs" "it stays a draft" "${WORK_DIR}" publish_run tampered "commit builtsha" unused "" yes
  expect_no_publish tampered
  PUBLISH_ASSETS=swapped expect_refused "publish, two stored digests exchanged" "it stays a draft" \
    "${WORK_DIR}" publish_run swapped "commit builtsha" unused
  expect_no_publish swapped
  PUBLISH_ASSETS=error expect_refused "publish, asset listing fails" "could not read the assets of release v1.2.3-rc.1" \
    "${WORK_DIR}" publish_run assets-fail "commit builtsha" unused
  expect_no_publish assets-fail
}

# --- check-workflow-expressions.sh ------------------------------------------

test_workflow_expressions() {
  local dir="${WORK_DIR}/workflows" check
  check="${SCRIPTS_DIR}/check-workflow-expressions.sh"
  mkdir -p "${dir}"
  # shellcheck disable=SC2016 # reason: the workflows hold ${{ }} expressions that must stay literal
  printf '%s\n' 'jobs:' '  build:' '    steps:' '      - name: Check' '        env:' \
    '          TAG: ${{ github.ref_name }}' '        run: |' '          echo "${TAG}"' \
    '      - uses: actions/upload-artifact@v7' '        with:' '          path: dist/${{ steps.tag.outputs.version }}' \
    '      - run: echo done' '        env:' '          SHA: ${{ github.sha }}' >"${dir}/clean.yml"
  # shellcheck disable=SC2016 # reason: as above
  printf '%s\n' 'jobs:' '  build:' '    steps:' '      - name: Check' \
    '        run: scripts/release-tag.sh "${{ github.ref_name }}"' >"${dir}/inline.yml"
  # shellcheck disable=SC2016 # reason: as above
  printf '%s\n' 'jobs:' '  build:' '    steps:' '      - run: |' '          echo one' '' \
    '          echo "${{ github.event.head_commit.message }}"' >"${dir}/block.yml"

  # shellcheck disable=SC2016 # reason: as above
  printf '%s\n' 'jobs:' '  build:' '    steps:' '      - "run": echo "${{ github.ref_name }}"' >"${dir}/quoted.yml"
  # shellcheck disable=SC2016 # reason: as above
  printf '%s\n' 'jobs:' '  build:' '    steps:' "      - 'run' : |" '          echo "${{ github.ref_name }}"' >"${dir}/spaced.yml"
  # A file that ends inside a run script, and one whose first line is an
  # indented comment: the second is not part of the first one's script.
  printf '%s\n' 'jobs:' '  build:' '    steps:' '      - run: |' '          echo one' >"${dir}/ends-in-run.yml"
  # shellcheck disable=SC2016 # reason: as above
  printf '%s\n' '            # ${{ github.sha }} in a comment' 'jobs: {}' >"${dir}/starts-indented.yml"

  expect_ok "expressions only outside run scripts" "${WORK_DIR}" "${check}" "${dir}/clean.yml"
  expect_refused "an expression in an inline run script" "inline.yml:5:" "${WORK_DIR}" "${check}" "${dir}/clean.yml" "${dir}/inline.yml"
  expect_refused "an expression in a block run script" "block.yml:7:" "${WORK_DIR}" "${check}" "${dir}/block.yml"
  expect_refused "an expression under a quoted run key" "quoted.yml:4:" "${WORK_DIR}" "${check}" "${dir}/quoted.yml"
  expect_refused "an expression under a spaced, quoted run key" "spaced.yml:5:" "${WORK_DIR}" "${check}" "${dir}/spaced.yml"
  expect_ok "a run script does not reach into the next file" "${WORK_DIR}" "${check}" "${dir}/ends-in-run.yml" "${dir}/starts-indented.yml"
}

# --- check-release-workflow.sh ----------------------------------------------

# workflow_case NAME OLD NEW [OLD NEW]...: writes a copy of the release
# workflow with each text OLD replaced by its NEW, and sets WORKFLOW_FILE to
# its path.
workflow_case() {
  local name="${1}" source file content old new
  shift
  source="${SCRIPTS_DIR}/../.github/workflows/release.yml"
  file="${WORK_DIR}/workflow-${name}.yml"
  WORKFLOW_FILE="${file}"
  content="$(<"${source}")"
  while [[ "$#" -ge 2 ]]; do
    old="${1}" new="${2}"
    shift 2
    if [[ "${content}" != *"${old}"* ]]; then
      fail "workflow case ${name}: the workflow does not hold ${old@Q}"
    fi
    content="${content/"${old}"/"${new}"}"
  done
  printf '%s\n' "${content}" >"${file}"
}

# workflow_refused CASE MESSAGE IMAGE NAME OLD NEW [OLD NEW]...: the check
# refuses the changed copy with MESSAGE.
workflow_refused() {
  local case_name="${1}" message="${2}" image="${3}"
  shift 3
  workflow_case "$@"
  expect_refused "${case_name}" "${message}" "${WORK_DIR}" "${SCRIPTS_DIR}/check-release-workflow.sh" "${WORKFLOW_FILE}" "${image}"
}

test_release_workflow() {
  local image="${1}" check file
  check="${SCRIPTS_DIR}/check-release-workflow.sh"
  local check_step=$'      - name: Check the release files\n        env:\n          RELEASE_TAG: ${{ needs.build.outputs.tag }}\n        run: scripts/check-release-dist.sh release "${RELEASE_TAG#v}"\n\n'
  local attest_step=$'      - name: Attest the release files\n        uses: actions/attest@v4\n        with:\n          subject-path: release/stateradar_*\n\n'

  workflow_case unchanged 'name: Release' 'name: Release'
  file="${WORKFLOW_FILE}"
  expect_ok "the reviewed release workflow" "${WORK_DIR}" "${check}" "${file}" "${image}"

  workflow_case token-write $'\npermissions:\n  contents: read\n' $'\npermissions:\n  contents: write\n'
  file="${WORKFLOW_FILE}"
  expect_refused "workflow token that can write" "the permissions of the workflow is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case token-default $'\npermissions:\n  contents: read\n' $'\n'
  file="${WORKFLOW_FILE}"
  expect_refused "workflow without permissions" "the permissions of the workflow is null" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case build-oidc $'      contents: read\n    outputs:' $'      contents: read\n      id-token: write\n    outputs:'
  file="${WORKFLOW_FILE}"
  expect_refused "build with an OIDC token" "the permissions of build is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case publish-packages $'      attestations: write\n' $'      attestations: write\n      packages: write\n'
  file="${WORKFLOW_FILE}"
  expect_refused "publish with another permission" "the permissions of publish is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case publish-no-attestations $'      attestations: write\n' ''
  file="${WORKFLOW_FILE}"
  expect_refused "publish without attestations write" "the permissions of publish is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case persist $'          fetch-depth: 0\n          persist-credentials: false\n' $'          fetch-depth: 0\n'
  file="${WORKFLOW_FILE}"
  expect_refused "checkout that keeps its credentials" "persist-credentials of the checkout steps is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case tag-check-ignored $'        run: scripts/release-tag.sh\n' $'        run: scripts/release-tag.sh || true\n'
  file="${WORKFLOW_FILE}"
  expect_refused "tag check whose failure is ignored" "the steps of build is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case step-continues $'        id: tag\n' $'        id: tag\n        continue-on-error: true\n'
  file="${WORKFLOW_FILE}"
  expect_refused "step with continue-on-error" "with if: or continue-on-error is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case job-if $'    name: Publish\n' $'    name: Publish\n    if: always()\n'
  file="${WORKFLOW_FILE}"
  expect_refused "job with if:" "with if: or continue-on-error is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case check-deleted "${check_step}" ''
  file="${WORKFLOW_FILE}"
  expect_refused "publish without the file check" "the steps of publish is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case attest-first "${check_step}${attest_step}" "${attest_step}${check_step}"
  file="${WORKFLOW_FILE}"
  expect_refused "attesting before the file check" "the steps of publish is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case step-after-publish $'        run: scripts/publish-release.sh release' $'        run: scripts/publish-release.sh release\n\n      - name: Extra\n        run: echo extra'
  file="${WORKFLOW_FILE}"
  expect_refused "a step after publishing" "the steps of publish is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case attest-subset 'subject-path: release/stateradar_*' 'subject-path: release/stateradar_*.zip'
  file="${WORKFLOW_FILE}"
  expect_refused "attesting some of the files" "the inputs of the attest step is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case cancel 'cancel-in-progress: false' 'cancel-in-progress: true'
  file="${WORKFLOW_FILE}"
  expect_refused "a later run cancels a release" "the concurrency is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case branches $'    tags:\n' $'    branches:\n      - main\n    tags:\n'
  file="${WORKFLOW_FILE}"
  expect_refused "a branch trigger" "the trigger (on:) is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case no-needs $'    needs: build\n' ''
  file="${WORKFLOW_FILE}"
  expect_refused "publish without needs" "the needs of publish is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case extra-job $'jobs:\n' $'jobs:\n  extra:\n    runs-on: ubuntu-26.04\n    steps:\n      - run: echo extra\n'
  file="${WORKFLOW_FILE}"
  expect_refused "another job" "the jobs is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case duplicate $'    needs: build\n' $'    needs: build\n    needs: build\n'
  file="${WORKFLOW_FILE}"
  expect_refused "a duplicated key" "the duplicated keys is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case two-documents 'name: Release' $'name: Other\n---\nname: Release'
  file="${WORKFLOW_FILE}"
  expect_refused "two YAML documents" "holds 2 YAML documents" "${WORK_DIR}" "${check}" "${file}" "${image}"

  # if: and continue-on-error on a step of each job and on each job.
  workflow_refused "a step with if:" "with if: or continue-on-error is" "${image}" step-if \
    $'        id: tag\n' $'        id: tag\n        if: always()\n'
  workflow_refused "the file check with if:" "with if: or continue-on-error is" "${image}" check-if \
    $'      - name: Check the release files\n' $'      - name: Check the release files\n        if: success()\n'
  workflow_refused "build with continue-on-error" "with if: or continue-on-error is" "${image}" build-continues \
    $'    name: Build\n' $'    name: Build\n    continue-on-error: true\n'
  workflow_refused "publish with continue-on-error" "with if: or continue-on-error is" "${image}" publish-continues \
    $'    name: Publish\n' $'    name: Publish\n    continue-on-error: true\n'

  # Aliases are compared as their values, and merge keys are refused.
  workflow_case alias-same $'          fetch-depth: 0\n          persist-credentials: false\n' \
    $'          fetch-depth: 0\n          persist-credentials: &keep false\n' \
    $'        with:\n          persist-credentials: false\n\n      - name: Download' \
    $'        with:\n          persist-credentials: *keep\n\n      - name: Download'
  expect_ok "an alias that repeats the reviewed value" "${WORK_DIR}" "${check}" "${WORKFLOW_FILE}" "${image}"
  workflow_refused "an alias that brings another value" "persist-credentials of the checkout steps is" "${image}" alias-other \
    $'          fetch-depth: 0\n' $'          fetch-depth: &deep 0\n' \
    $'        with:\n          persist-credentials: false\n\n      - name: Download' \
    $'        with:\n          persist-credentials: *deep\n\n      - name: Download'
  workflow_refused "a merge key" "the merge keys is" "${image}" merge \
    $'        env:\n          RELEASE_TAG: ${{ steps.tag.outputs.tag }}\n' \
    $'        env: &tagenv\n          RELEASE_TAG: ${{ steps.tag.outputs.tag }}\n' \
    $'        env:\n          GH_TOKEN: ${{ github.token }}\n' \
    $'        env:\n          <<: *tagenv\n          GH_TOKEN: ${{ github.token }}\n'

  # Keys and values only the rows of whole parts pin.
  workflow_refused "workflow defaults" "the workflow outside its jobs is" "${image}" defaults \
    $'  cancel-in-progress: false\n' $'  cancel-in-progress: false\n\ndefaults:\n  run:\n    shell: sh\n'
  workflow_refused "workflow env" "the workflow outside its jobs is" "${image}" workflow-env \
    $'  cancel-in-progress: false\n' $'  cancel-in-progress: false\n\nenv:\n  EXTRA: value\n'
  workflow_refused "build in a container" "the job build without its steps is" "${image}" container \
    $'    name: Build\n' $'    name: Build\n    container: alpine:3\n'
  workflow_refused "build env" "the job build without its steps is" "${image}" build-env \
    $'    name: Build\n' $'    name: Build\n    env:\n      EXTRA: value\n'
  workflow_refused "build on a self-hosted runner" "the job build without its steps is" "${image}" self-hosted \
    $'    runs-on: ubuntu-26.04\n    timeout-minutes: 20\n' $'    runs-on: self-hosted\n    timeout-minutes: 20\n'
  workflow_refused "a build output set to a literal" "the job build without its steps is" "${image}" output-literal \
    $'      tag: ${{ steps.tag.outputs.tag }}\n' $'      tag: v9.9.9\n'
  workflow_refused "publish with services" "the job publish without its steps is" "${image}" services \
    $'    name: Publish\n' $'    name: Publish\n    services:\n      extra:\n        image: alpine:3\n'
  workflow_refused "publish with another timeout" "the job publish without its steps is" "${image}" timeout \
    $'    timeout-minutes: 15\n' $'    timeout-minutes: 300\n'
  workflow_refused "build checkout of another ref" "build step 1 is" "${image}" checkout-ref \
    $'          fetch-depth: 0\n' $'          fetch-depth: 0\n          ref: main\n'
  workflow_refused "a step shell" "build step 2 is" "${image}" shell \
    $'        id: tag\n' $'        id: tag\n        shell: sh {0}\n'
  workflow_refused "a build env literal" "build step 3 is" "${image}" build-step-env \
    $'          RELEASE_TAG: ${{ steps.tag.outputs.tag }}\n' $'          RELEASE_TAG: v9.9.9\n'
  workflow_refused "upload kept longer" "build step 4 is" "${image}" retention \
    $'          retention-days: 7\n' $'          retention-days: 90\n'
  workflow_refused "upload without the checksums file" "build step 4 is" "${image}" upload-path \
    $'            dist/stateradar_${{ steps.tag.outputs.version }}_checksums.txt\n' ''
  workflow_refused "publish checkout with a token" "publish step 1 is" "${image}" checkout-token \
    $'        with:\n          persist-credentials: false\n\n      - name: Download' \
    $'        with:\n          persist-credentials: false\n          token: ${{ github.token }}\n\n      - name: Download'
  workflow_refused "download from another run" "publish step 2 is" "${image}" run-id \
    $'          path: release\n' $'          path: release\n          run-id: 1\n'
  workflow_refused "download from another repository" "publish step 2 is" "${image}" repository \
    $'          path: release\n' $'          path: release\n          repository: other/repository\n'
  workflow_refused "download of another artifact" "publish step 2 is" "${image}" artifact-name \
    $'          name: release-files\n          path: release\n' $'          name: other-files\n          path: release\n'
  workflow_refused "a working directory" "publish step 3 is" "${image}" working-directory \
    $'      - name: Check the release files\n' $'      - name: Check the release files\n        working-directory: release\n'
  workflow_refused "a renamed attest step" "publish step 4 is" "${image}" attest-name \
    $'      - name: Attest the release files\n' $'      - name: Attest\n'
  workflow_refused "a publish env literal" "publish step 5 is" "${image}" publish-env \
    $'          RELEASE_TAG: ${{ needs.build.outputs.tag }}\n        run: scripts/publish-release.sh release' \
    $'          RELEASE_TAG: v9.9.9\n        run: scripts/publish-release.sh release'

  file="${WORK_DIR}/workflow-not-yaml.yml"
  printf 'jobs: [\n' >"${file}"
  expect_refused "a file that is not YAML" "could not parse" "${WORK_DIR}" "${check}" "${file}" "${image}"
  ln -s workflow-unchanged.yml "${WORK_DIR}/workflow-link.yml"
  expect_refused "a symlinked workflow" "must be a regular file" "${WORK_DIR}" "${check}" "${WORK_DIR}/workflow-link.yml" "${image}"
}

# --- check-release-binary.sh ------------------------------------------------

# replace_linux_archives DIR VERSION SOURCE_DIR: both linux archives get the
# files of SOURCE_DIR, so the case holds whatever the Docker host's
# architecture.
replace_linux_archives() {
  local dir="${1}" version="${2}" source="${3}" arch
  for arch in amd64 arm64; do
    (cd "${source}" && tar -czf "${dir}/stateradar_${version}_linux_${arch}.tar.gz" -- *)
  done
}

test_check_binary() {
  local dist="${1}" version="${2}" image="${3}" check dir source target
  check="${SCRIPTS_DIR}/check-release-binary.sh"
  source="${WORK_DIR}/wrong-version"
  mkdir -p "${source}"
  printf 'license\n' >"${source}/LICENSE"
  printf 'readme\n' >"${source}/README.md"
  printf '#!/bin/sh\necho "stateradar v9.9.9"\n' >"${source}/stateradar"
  chmod +x "${source}/stateradar"

  dir="${WORK_DIR}/binary-wrong-version"
  cp -R "${dist}" "${dir}"
  replace_linux_archives "${dir}" "${version}" "${source}"
  expect_refused "a binary that prints another version" "prints 'stateradar v9.9.9', expected 'stateradar v${version}'" "${WORK_DIR}" "${check}" "${dir}" "${version}" "${image}"

  printf 'extra\n' >"${source}/extra.txt"
  dir="${WORK_DIR}/binary-extra-member"
  cp -R "${dist}" "${dir}"
  replace_linux_archives "${dir}" "${version}" "${source}"
  expect_refused "an archive with an extra file" "linux_amd64.tar.gz holds" "${WORK_DIR}" "${check}" "${dir}" "${version}" "${image}"

  # One archive of each target in turn holds an extra file, so every target
  # is checked; then a tar.gz and a zip whose binary is a symlink.
  make_members "${WORK_DIR}/members-extra" stateradar extra
  make_members "${WORK_DIR}/members-extra-windows" stateradar.exe extra
  make_members "${WORK_DIR}/members-link" stateradar link
  make_members "${WORK_DIR}/members-link-windows" stateradar.exe link
  for target in "${TARGETS[@]}"; do
    source="${WORK_DIR}/members-extra"
    if [[ "${target}" == windows_* ]]; then
      source="${WORK_DIR}/members-extra-windows"
    fi
    dir="$(binary_case "extra-${target}" "${dist}" "${version}")"
    repack "${dir}/stateradar_${version}_${target}" "${source}"
    expect_refused "an extra file in the ${target%%.*} archive" "stateradar_${version}_${target} holds 'LICENSE README.md extra.txt" \
      "${WORK_DIR}" "${check}" "${dir}" "${version}" "${image}"
  done
  dir="$(binary_case link-tar "${dist}" "${version}")"
  repack "${dir}/stateradar_${version}_linux_amd64.tar.gz" "${WORK_DIR}/members-link"
  expect_refused "a symlink in a tar.gz archive" "linux_amd64.tar.gz holds a member that is not a regular file" \
    "${WORK_DIR}" "${check}" "${dir}" "${version}" "${image}"
  dir="$(binary_case link-zip "${dist}" "${version}")"
  repack "${dir}/stateradar_${version}_windows_amd64.zip" "${WORK_DIR}/members-link-windows"
  expect_refused "a symlink in a zip archive" "windows_amd64.zip holds a member that is not a regular file" \
    "${WORK_DIR}" "${check}" "${dir}" "${version}" "${image}"
}

# make_members DIR BINARY KIND: LICENSE, README.md and BINARY, plus extra.txt
# for KIND extra, or BINARY as a symlink for KIND link.
make_members() {
  local dir="${1}" binary="${2}" kind="${3}"
  mkdir -p "${dir}"
  printf 'license\n' >"${dir}/LICENSE"
  printf 'readme\n' >"${dir}/README.md"
  case "${kind}" in
    extra)
      printf 'binary\n' >"${dir}/${binary}"
      printf 'extra\n' >"${dir}/extra.txt"
      ;;
    link) ln -s /bin/sh "${dir}/${binary}" ;;
    *) die "make_members: unknown kind ${kind}" ;;
  esac
}

# binary_case NAME DIST VERSION: prints a new directory holding a copy of the
# snapshot's archives and checksums file.
binary_case() {
  local dir="${WORK_DIR}/binary-${1}"
  mkdir -p "${dir}"
  cp -- "${2}/stateradar_${3}_"* "${dir}/"
  printf '%s\n' "${dir}"
}

# repack ARCHIVE SOURCE_DIR: replaces the archive with one of SOURCE_DIR's
# files, symlinks stored as symlinks.
repack() {
  local archive="${1}" source="${2}"
  rm -f -- "${archive}"
  if [[ "${archive}" == *.zip ]]; then
    (cd "${source}" && zip -q -y -X "${archive}" ./*)
  else
    (cd "${source}" && tar -czf "${archive}" -- *)
  fi
}

main() {
  local sandboxed="" what="release check"
  if [[ "${1:-}" == "--sandboxed" ]]; then
    sandboxed=1
    what="release script"
    shift
  fi
  [[ "$#" -eq 4 ]] || die "usage: scripts/test-release-scripts.sh DIST VERSION IMAGE YQ_IMAGE"
  local dist version="${2}" image="${3}" yq_image="${4}"
  dist="$(cd "${1}" && pwd)"
  SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  trap cleanup EXIT
  WORK_DIR="$(mktemp -d)"

  if [[ -n "${sandboxed}" ]]; then
    # The sandbox has the tree at /src.
    [[ "${SCRIPTS_DIR}" == "/src/scripts" || ("${GITHUB_ACTIONS:-}" == "true" && "${RUNNER_ENVIRONMENT:-}" == "github-hosted") ]] ||
      die "these cases run only through scripts/run-sandboxed.sh"
    test_release_tag
    test_action_version
    test_check_dist
    test_publish
    test_workflow_expressions
  else
    "${SCRIPTS_DIR}/run-sandboxed.sh" bash scripts/test-release-scripts.sh --sandboxed "$@"
    test_release_workflow "${yq_image}"
    test_check_binary "${dist}" "${version}" "${image}"
  fi

  if [[ "${FAILURES}" -ne 0 ]]; then
    die "${FAILURES} case(s) failed"
  fi
  log "all ${CASES} ${what} cases passed"
}

main "$@"
