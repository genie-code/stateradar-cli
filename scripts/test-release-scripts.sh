#!/usr/bin/env bash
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
# Usage: scripts/test-release-scripts.sh DIST VERSION IMAGE YQ_IMAGE
#   DIST      GoReleaser's dist of a snapshot build that passed
#             check-release-dist.sh and check-release-binary.sh
#   VERSION   the version in its file names
#   IMAGE     the image check-release-binary.sh runs the binary in
#   YQ_IMAGE  the image check-release-workflow.sh parses the workflow with
#
# Run by make release-check. Requires: bash 4.4+, git 2.32+, docker (daemon
# running), jq, tar, zip, sha256sum, mktemp and sort.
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
  local outputs="${WORK_DIR}/github-output" name side_commit main_commit lost content
  local refused_name='is not a release version'
  make_tag_repo "${repo}"
  main_commit="$(git_in "${repo}" rev-parse main)"
  side_commit="$(git_in "${repo}" rev-parse side)"

  expect_ok "annotated tag on main" "${repo}" tag_run "${repo}" v0.1.0
  expect_output "annotated tag on main" $'tag=v0.1.0\nversion=0.1.0\nprerelease=false'
  expect_ok "lightweight pre-release tag on main" "${repo}" tag_run "${repo}" v0.1.1-rc.1
  expect_output "lightweight pre-release tag on main" $'tag=v0.1.1-rc.1\nversion=0.1.1-rc.1\nprerelease=true'
  git_in "${repo}" tag v0.1.1-alpha.1 main
  expect_ok "alpha pre-release tag on main" "${repo}" tag_run "${repo}" v0.1.1-alpha.1
  expect_output "alpha pre-release tag on main" $'tag=v0.1.1-alpha.1\nversion=0.1.1-alpha.1\nprerelease=true'
  git_in "${repo}" tag -a v0.1.1-beta.1 -m v0.1.1-beta.1 main
  expect_ok "beta pre-release tag on main" "${repo}" tag_run "${repo}" v0.1.1-beta.1
  expect_output "beta pre-release tag on main" $'tag=v0.1.1-beta.1\nversion=0.1.1-beta.1\nprerelease=true'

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
  if [[ "${content}" != $'earlier=kept\ntag=v0.1.0\nversion=0.1.0\nprerelease=false\n' ]]; then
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
    env GITHUB_REF=refs/tags/v0.1.0 GITHUB_SHA="${main_commit}" GITHUB_OUTPUT= "${SCRIPTS_DIR}/release-tag.sh"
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
}

# --- publish-release.sh -----------------------------------------------------

# A stand-in for gh: it answers the calls publish-release.sh makes from FAKE_*
# variables and appends each call, with its arguments, to FAKE_LOG.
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
# PUBLISH_TAG, PUBLISH_DIR and PUBLISH_VIEW_ERROR, set for one call, change the
# tag, the directory of the files and the error the release lookup gives.
publish_run() {
  local name="${1}" dir="${PUBLISH_DIR:-${WORK_DIR}/dist-ok}"
  env PATH="${WORK_DIR}/bin:${PATH}" FAKE_LOG="${WORK_DIR}/gh-${name}.log" FAKE_DIR="${dir}" \
    FAKE_REF_OBJECT="${2}" FAKE_TAG_TARGET="${3}" FAKE_EXISTING="${5:-}" FAKE_TAMPER="${6:-}" \
    FAKE_VIEW_ERROR="${PUBLISH_VIEW_ERROR:-}" RELEASE_TAG="${PUBLISH_TAG:-v1.2.3-rc.1}" RELEASE_PRERELEASE="${4}" \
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

# expect_create CASE NAME FLAGS: the run created the draft with exactly these
# arguments, FLAGS being what follows the notes.
expect_create() {
  local case_name="${1}" name="${2}" flags="${3}" line want got="" calls
  local -a files
  files=("${WORK_DIR}/dist-ok"/stateradar_*)
  want="gh release create v1.2.3-rc.1 ${files[*]} --repo o/r --verify-tag --draft --title v1.2.3-rc.1"
  want+=" --notes stateradar v1.2.3-rc.1, built from builtsha. How to install it and verify the files"
  want+=" (sha256sum and gh attestation verify): https://github.com/o/r/blob/v1.2.3-rc.1/README.md#install${flags}"
  calls="$(gh_log "${name}")"
  while IFS= read -r line; do
    if [[ "${line}" == "gh release create "* ]]; then
      got="${line}"
    fi
  done <<<"${calls}"
  if [[ "${got}" != "${want}" ]]; then
    fail "${case_name}: created the release with '${got}', expected '${want}'"
  fi
}

test_publish() {
  local calls dir
  write_fake_gh "${WORK_DIR}/bin"

  expect_ok "publish, annotated tag, pre-release" "${WORK_DIR}" publish_run annotated "tag t1" builtsha true
  calls="$(gh_log annotated)"
  if [[ "${calls}" != *"--draft"*"--prerelease --latest=false"* || "${calls}" != *"release edit v1.2.3-rc.1 --repo o/r --draft=false"* ]]; then
    fail "publish, annotated tag, pre-release: expected a draft pre-release, then publishing: ${calls}"
  fi
  expect_create "publish, annotated tag, pre-release" annotated " --prerelease --latest=false"
  expect_ok "publish, lightweight tag, release" "${WORK_DIR}" publish_run lightweight "commit builtsha" unused false
  calls="$(gh_log lightweight)"
  if [[ "${calls}" == *"--prerelease"* || "${calls}" != *"release edit"* ]]; then
    fail "publish, lightweight tag, release: expected a published release that is no pre-release: ${calls}"
  fi
  expect_create "publish, lightweight tag, release" lightweight ""

  PUBLISH_TAG='v1.2.3;x' expect_refused "publish, tag that is not a release version" "is not a release version" \
    "${WORK_DIR}" publish_run bad-tag "commit builtsha" unused false
  calls="$(gh_log bad-tag)"
  if [[ -n "${calls}" ]]; then
    fail "publish, tag that is not a release version: called gh: ${calls}"
  fi
  dir="$(dist_case six-files)"
  rm "${dir}/stateradar_1.2.3_darwin_arm64.tar.gz"
  PUBLISH_DIR="${dir}" expect_refused "publish, six files" "found 6 files" \
    "${WORK_DIR}" publish_run six-files "commit builtsha" unused false
  expect_no_create six-files
  dir="$(dist_case eight-files)"
  printf 'extra\n' >"${dir}/stateradar_1.2.3_extra.txt"
  PUBLISH_DIR="${dir}" expect_refused "publish, eight files" "found 8 files" \
    "${WORK_DIR}" publish_run eight-files "commit builtsha" unused false
  expect_no_create eight-files
  PUBLISH_VIEW_ERROR='HTTP 502: Bad Gateway' expect_refused "publish, release lookup fails" "could not tell whether release" \
    "${WORK_DIR}" publish_run lookup-fails "commit builtsha" unused false
  expect_no_create lookup-fails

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

# workflow_case NAME OLD NEW: writes a copy of the release workflow with the
# text OLD replaced by NEW, and sets WORKFLOW_FILE to its path.
workflow_case() {
  local name="${1}" old="${2}" new="${3}" source file content
  source="${SCRIPTS_DIR}/../.github/workflows/release.yml"
  file="${WORK_DIR}/workflow-${name}.yml"
  WORKFLOW_FILE="${file}"
  content="$(<"${source}")"
  if [[ "${content}" != *"${old}"* ]]; then
    fail "workflow case ${name}: the workflow does not hold ${old@Q}"
  fi
  printf '%s\n' "${content/"${old}"/"${new}"}" >"${file}"
}

test_release_workflow() {
  local image="${1}" check file
  check="${SCRIPTS_DIR}/check-release-workflow.sh"
  local check_step=$'      - name: Check the release files\n        env:\n          RELEASE_TAG: ${{ needs.build.outputs.tag }}\n        run: scripts/check-release-dist.sh release "${RELEASE_TAG#v}"\n\n'
  local attest_step=$'      - name: Attest the release files\n        uses: actions/attest-build-provenance@v4\n        with:\n          subject-path: release/stateradar_*\n\n'

  workflow_case unchanged 'name: Release' 'name: Release'
  file="${WORKFLOW_FILE}"
  expect_ok "the reviewed release workflow" "${WORK_DIR}" "${check}" "${file}" "${image}"

  workflow_case token-write $'\npermissions:\n  contents: read\n' $'\npermissions:\n  contents: write\n'
  file="${WORKFLOW_FILE}"
  expect_refused "workflow token that can write" "the workflow's permissions is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  workflow_case token-default $'\npermissions:\n  contents: read\n' $'\n'
  file="${WORKFLOW_FILE}"
  expect_refused "workflow without permissions" "the workflow's permissions is null" "${WORK_DIR}" "${check}" "${file}" "${image}"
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
  [[ "$#" -eq 4 ]] || die "usage: scripts/test-release-scripts.sh DIST VERSION IMAGE YQ_IMAGE"
  local dist version="${2}" image="${3}" yq_image="${4}"
  dist="$(cd "${1}" && pwd)"
  SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  trap cleanup EXIT
  WORK_DIR="$(mktemp -d)"

  test_release_tag
  test_check_dist
  test_publish
  test_workflow_expressions
  test_release_workflow "${yq_image}"
  test_check_binary "${dist}" "${version}" "${image}"

  if [[ "${FAILURES}" -ne 0 ]]; then
    die "${FAILURES} case(s) failed"
  fi
  log "all ${CASES} release script cases passed"
}

main "$@"
