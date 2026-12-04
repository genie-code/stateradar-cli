#!/usr/bin/env bash
#
# Tests the guards of the release scripts, in both directions: each case
# that must pass passes, and each case that must be refused is refused with
# the message of the guard meant to refuse it, so a refusal for another
# reason fails the test too.
#
# - scripts/release-tag.sh against a throwaway repository: release versions
#   on main pass; moving and malformed tags, tags off main, a tag that moved,
#   a checkout elsewhere, a shallow checkout and a missing origin/main are
#   refused, and a tag name holding shell syntax runs nothing.
# - scripts/check-release-dist.sh against made-up release files.
# - scripts/publish-release.sh against a stand-in for gh.
# - scripts/check-workflow-expressions.sh against made-up workflows.
# - scripts/check-release-binary.sh against copies of a snapshot build with a
#   binary that reports the wrong version, and an archive with an extra file.
#
# Usage: scripts/test-release-scripts.sh DIST VERSION IMAGE
#   DIST     GoReleaser's dist of a snapshot build that passed
#            check-release-dist.sh and check-release-binary.sh
#   VERSION  the version in its file names
#   IMAGE    the image check-release-binary.sh runs the binary in
#
# Run by make release-check. Requires: bash 4.4+, git 2.32+, docker (daemon
# running), tar, sha256sum, mktemp and sort.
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

make_tag_repo() {
  local repo="${1}"
  git init -q -b main "${repo}"
  git_in "${repo}" commit -q --allow-empty -m one
  git_in "${repo}" update-ref refs/remotes/origin/main HEAD
  git_in "${repo}" tag -a v0.1.0 -m v0.1.0
  git_in "${repo}" tag v0.1.1-rc.1
  git_in "${repo}" tag v1
  git_in "${repo}" checkout -q -b side
  git_in "${repo}" commit -q --allow-empty -m side
  git_in "${repo}" tag -a v0.2.0 -m v0.2.0
  git_in "${repo}" tag v0.2.1
  git_in "${repo}" checkout -q main
}

# tag_run REPO TAG [RUN_SHA]: checks out the tag and runs release-tag.sh as
# the workflow would, for a run started by that tag.
tag_run() {
  local repo="${1}" tag="${2}" sha="${3:-}"
  git_in "${repo}" checkout -q --detach "refs/tags/${tag}^{commit}"
  if [[ -z "${sha}" ]]; then
    sha="$(git_in "${repo}" rev-parse "refs/tags/${tag}^{commit}")"
  fi
  env GITHUB_REF="refs/tags/${tag}" GITHUB_SHA="${sha}" GITHUB_OUTPUT= "${SCRIPTS_DIR}/release-tag.sh"
}

test_release_tag() {
  local repo="${WORK_DIR}/repo" shallow="${WORK_DIR}/shallow" name side_commit main_commit
  local refused_name='is not a release version'
  make_tag_repo "${repo}"
  main_commit="$(git_in "${repo}" rev-parse main)"
  side_commit="$(git_in "${repo}" rev-parse side)"

  expect_ok "annotated tag on main" "${repo}" tag_run "${repo}" v0.1.0
  expect_output "annotated tag on main" $'tag=v0.1.0\nversion=0.1.0\nprerelease=false'
  expect_ok "lightweight pre-release tag on main" "${repo}" tag_run "${repo}" v0.1.1-rc.1
  expect_output "lightweight pre-release tag on main" $'tag=v0.1.1-rc.1\nversion=0.1.1-rc.1\nprerelease=true'

  expect_refused "annotated tag off main" "is not on origin/main" "${repo}" tag_run "${repo}" v0.2.0
  expect_refused "lightweight tag off main" "is not on origin/main" "${repo}" tag_run "${repo}" v0.2.1
  expect_refused "moving major tag" "${refused_name}" "${repo}" tag_run "${repo}" v1
  for name in v1.2 v01.2.3 v1.2.3+build.1 v1.2.3-foo.1 v1.2.3-rc.0 v1.2.3-rc V1.2.3 v1.2.3.4; do
    git_in "${repo}" tag "${name}" main
    expect_refused "tag ${name}" "${refused_name}" "${repo}" tag_run "${repo}" "${name}"
  done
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
    env GITHUB_REF=refs/tags/v0.1.0 GITHUB_SHA="${main_commit}" GITHUB_OUTPUT= "${SCRIPTS_DIR}/release-tag.sh"
  git_in "${repo}" update-ref -d refs/remotes/origin/main
  expect_refused "origin/main not fetched" "was not fetched" "${repo}" tag_run "${repo}" v0.1.0
  git_in "${repo}" update-ref refs/remotes/origin/main "${main_commit}"

  git clone -q --depth 1 --branch v0.1.0 "file://${repo}" "${shallow}" 2>/dev/null # reason: clone warns about the detached tag checkout
  git_in "${shallow}" update-ref refs/remotes/origin/main HEAD
  expect_refused "shallow checkout" "the checkout is shallow" "${shallow}" tag_run "${shallow}" v0.1.0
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
}

# --- publish-release.sh -----------------------------------------------------

# A stand-in for gh: it answers the calls publish-release.sh makes from FAKE_*
# variables and appends each call to FAKE_LOG.
write_fake_gh() {
  local bin="${1}"
  mkdir -p "${bin}"
  cat >"${bin}/gh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >>"${FAKE_LOG}"
case "${1} ${2}" in
  "api repos/o/r/git/ref/tags/"*) printf '%s\n' "${FAKE_REF_OBJECT}" ;;
  "api repos/o/r/git/tags/"*) printf 'commit %s\n' "${FAKE_TAG_TARGET}" ;;
  "release create") ;;
  "release edit") ;;
  "release view")
    if [[ "$*" == *isDraft* ]]; then
      if [[ -n "${FAKE_EXISTING}" ]]; then
        printf '%s\n' "${FAKE_EXISTING}"
        exit 0
      fi
      printf 'release not found\n' >&2
      exit 1
    fi
    for file in "${FAKE_DIR}"/stateradar_*; do
      sum="$(sha256sum "${file}")"
      if [[ "${file}" == *linux_amd64* && -n "${FAKE_TAMPER}" ]]; then
        sum="0000${sum:4}"
      fi
      printf '%s sha256:%s\n' "${file##*/}" "${sum%% *}"
    done
    ;;
  *)
    printf 'unexpected gh call: %s\n' "$*" >&2
    exit 9
    ;;
esac
FAKE
  chmod +x "${bin}/gh"
}

# publish_run NAME REF_OBJECT TAG_TARGET PRERELEASE [EXISTING] [TAMPER]
publish_run() {
  local name="${1}"
  env PATH="${WORK_DIR}/bin:${PATH}" FAKE_LOG="${WORK_DIR}/gh-${name}.log" FAKE_DIR="${WORK_DIR}/dist-ok" \
    FAKE_REF_OBJECT="${2}" FAKE_TAG_TARGET="${3}" FAKE_EXISTING="${5:-}" FAKE_TAMPER="${6:-}" \
    RELEASE_TAG=v1.2.3-rc.1 RELEASE_PRERELEASE="${4}" GITHUB_REPOSITORY=o/r GITHUB_SHA=builtsha GH_TOKEN=unused \
    "${SCRIPTS_DIR}/publish-release.sh" "${WORK_DIR}/dist-ok"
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

test_publish() {
  local calls
  write_fake_gh "${WORK_DIR}/bin"

  expect_ok "publish, annotated tag, pre-release" "${WORK_DIR}" publish_run annotated "tag t1" builtsha true
  calls="$(gh_log annotated)"
  if [[ "${calls}" != *"--draft"*"--prerelease --latest=false"* || "${calls}" != *"release edit v1.2.3-rc.1 --repo o/r --draft=false"* ]]; then
    fail "publish, annotated tag, pre-release: expected a draft pre-release, then publishing: ${calls}"
  fi
  expect_ok "publish, lightweight tag, release" "${WORK_DIR}" publish_run lightweight "commit builtsha" unused false
  calls="$(gh_log lightweight)"
  if [[ "${calls}" == *"--prerelease"* || "${calls}" != *"release edit"* ]]; then
    fail "publish, lightweight tag, release: expected a published release that is no pre-release: ${calls}"
  fi

  expect_refused "publish, lightweight tag moved" "now names othersha" "${WORK_DIR}" publish_run moved "commit othersha" unused false
  expect_no_publish moved
  expect_refused "publish, annotated tag moved" "now names othersha" "${WORK_DIR}" publish_run moved-annotated "tag t1" othersha false
  expect_no_publish moved-annotated
  expect_refused "publish, release exists" "exists already" "${WORK_DIR}" publish_run existing "commit builtsha" unused false true
  expect_no_publish existing
  expect_refused "publish, stored digest differs" "it stays a draft" "${WORK_DIR}" publish_run tampered "commit builtsha" unused false "" yes
  expect_no_publish tampered
  expect_refused "publish, prerelease not a boolean" "must be true or false" "${WORK_DIR}" publish_run bad-flag "commit builtsha" unused yes
  expect_no_publish bad-flag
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

  expect_ok "expressions only outside run scripts" "${WORK_DIR}" "${check}" "${dir}/clean.yml"
  expect_refused "an expression in an inline run script" "inline.yml:5:" "${WORK_DIR}" "${check}" "${dir}/clean.yml" "${dir}/inline.yml"
  expect_refused "an expression in a block run script" "block.yml:7:" "${WORK_DIR}" "${check}" "${dir}/block.yml"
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
  local dist="${1}" version="${2}" image="${3}" check dir source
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
}

main() {
  [[ "$#" -eq 3 ]] || die "usage: scripts/test-release-scripts.sh DIST VERSION IMAGE"
  local dist version="${2}" image="${3}"
  dist="$(cd "${1}" && pwd)"
  SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  trap cleanup EXIT
  WORK_DIR="$(mktemp -d)"

  test_release_tag
  test_check_dist
  test_publish
  test_workflow_expressions
  test_check_binary "${dist}" "${version}" "${image}"

  if [[ "${FAILURES}" -ne 0 ]]; then
    die "${FAILURES} case(s) failed"
  fi
  log "all ${CASES} release script cases passed"
}

main "$@"
