#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Tests the GitHub Action (action.yml and action/) in both directions: each
# case that must pass passes, and each case that must be refused is refused
# with the message of the guard meant to refuse it. Nothing reaches the
# network or GitHub:
#
# - action/install.sh against a stand-in for gh, first on PATH, which
#   records its arguments and environment and serves made-up release files:
#   archives built with tar around a stand-in binary, and checksums files.
#   It is told to fail the download or the attestation. The cases check the
#   inputs, the runner OS and architecture, the checksums file, the
#   attestation, the archive's members, the outputs and GITHUB_PATH, that
#   nothing is downloaded before the inputs and the runner passed, that no
#   binary is unpacked before both checks passed, and that the step never
#   holds the StateRadar token.
# - action/scan.sh and action/report.sh with the stand-in binary, which
#   prints a report fixture of internal/report/testdata/action (rendered by
#   the CLI's report writer) and exits with a given code, and records its
#   arguments and whether it got the token. The cases check the exit code
#   passed through, the outputs, the log lines, the step summary, and that
#   server strings reach neither GITHUB_OUTPUT, GITHUB_ENV, GITHUB_PATH nor
#   the log.
# - action/set-output.sh and action/sha256.sh on their own.
# - the real linux binary of the snapshot in DIST, installed from its real
#   archive and run against an address where nothing listens, when this host
#   runs linux on amd64 or arm64 (otherwise the case says it was skipped).
# - scripts/check-action-metadata.sh against copies of action.yml and the
#   example workflows, each changed in one place.
# - that the Makefile wires these checks and gives its containers no network
#   (make -n), and what ci-local.sh runs, with a stand-in for make.
# - that action/*.sh holds none of a list of bash 4 constructs, since the
#   macOS runner images have bash 3.2. The list is not complete, and no
#   bash 3.2 runs here.
#
# Every case but those of check-action-metadata.sh, which starts Docker, runs
# in the sandbox of scripts/run-sandboxed.sh: this script starts itself again
# there with --sandboxed. So a case that misses its stand-in for gh, or a
# binary that falls back to its default address, finds no network and no
# login of this machine.
#
# GITHUB_OUTPUT is read with a model of the runner's parsing of the file
# (name=value lines, and name<<delimiter up to a line that is the
# delimiter), not with the runner itself.
#
# Usage: scripts/test-action.sh DIST VERSION YQ_IMAGE
#   DIST      GoReleaser's dist of a snapshot build that passed
#             check-release-dist.sh
#   VERSION   the version in its file names
#   YQ_IMAGE  the image check-action-metadata.sh parses YAML with
#
# Run by make release-check and make action-check from the repository root.
# Requires: bash 4.4+, docker (daemon running), what run-sandboxed.sh
# requires, make, jq, tar with gzip, sha256sum, od, tr, mktemp, sort, uname
# and grep.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'test-action: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
export LC_ALL=C

# sr_ and 43 characters, the shape of a machine API token.
readonly TOKEN="sr_TESTtokenTESTtokenTESTtokenTESTtokenTESTtok"
readonly V="9.8.7"
# Words only the hostile fixtures hold; none may reach what the wrapper
# writes outside the step summary and the report file.
readonly HOSTILE_WORDS=(forged boom backticks bell)

ROOT=""
ACTION_DIR=""
FIXTURES=""
WORK_DIR=""
BIN_DIR=""
FAILURES=0
CASES=0
RUN_STATUS=0
RUN_OUTPUT=""
CASE_DIR=""
REPORT_FILE=""
ACTION_VERSION=""
declare -A OUTPUTS=()
OUTPUT_ERROR=""

log() {
  printf 'test-action: %s\n' "$*" >&2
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

# expect_file NAME FILE TEXT: the file holds exactly TEXT, trailing
# newlines included.
expect_file() {
  local name="${1}" file="${2}" want="${3}" got
  got="$(
    cat -- "${file}"
    printf x
  )"
  if [[ "${got}" != "${want}x" ]]; then
    fail "${name}: ${file##*/} holds ${got%x}, expected ${want}"
  fi
}

# --- the runner's view of GITHUB_OUTPUT -------------------------------------

# parse_outputs FILE: fills OUTPUTS as the runner reads the file
# (actions/runner FileCommandManager: a line whose first "=" comes before
# any "<<" is name=value, otherwise name<<delimiter starts a value that ends
# at a line equal to the delimiter). A name set twice keeps its last value;
# OUTPUT_ERROR says what the runner would refuse.
parse_outputs() {
  local file="${1}" line name delimiter value before_equals before_heredoc i=0 found
  local -a lines
  OUTPUTS=()
  OUTPUT_ERROR=""
  mapfile -t lines <"${file}"
  while ((i < ${#lines[@]})); do
    line="${lines[i]}"
    i=$((i + 1))
    [[ -n "${line}" ]] || continue
    before_equals="${line%%=*}"
    before_heredoc="${line%%<<*}"
    if [[ "${before_equals}" != "${line}" ]] && { [[ "${before_heredoc}" == "${line}" ]] || ((${#before_equals} < ${#before_heredoc})); }; then
      OUTPUTS["${before_equals}"]="${line#*=}"
    elif [[ "${before_heredoc}" != "${line}" ]]; then
      name="${before_heredoc}"
      delimiter="${line#*<<}"
      value=""
      found=""
      while ((i < ${#lines[@]})); do
        line="${lines[i]}"
        i=$((i + 1))
        if [[ "${line}" == "${delimiter}" ]]; then
          found=1
          break
        fi
        value+="${value:+$'\n'}${line}"
        if [[ -z "${value}" ]]; then
          value=$'\n'
        fi
      done
      [[ -n "${found}" ]] || OUTPUT_ERROR="no line ends the value of ${name}"
      OUTPUTS["${name}"]="${value}"
    else
      OUTPUT_ERROR="a line is neither name=value nor name<<delimiter"
    fi
  done
}

# expect_outputs NAME FILE KEY=VALUE...: the file holds exactly these outputs.
expect_outputs() {
  local name="${1}" file="${2}" want got key
  shift 2
  parse_outputs "${file}"
  if [[ -n "${OUTPUT_ERROR}" ]]; then
    fail "${name}: the runner would refuse ${file##*/}: ${OUTPUT_ERROR}"
  fi
  want="$(printf '%s\n' "$@" | sort)"
  got="$(for key in "${!OUTPUTS[@]}"; do printf '%s=%s\n' "${key}" "${OUTPUTS[${key}]}"; done | sort)"
  if [[ "${got}" != "${want}" ]]; then
    fail "${name}: outputs are ${got@Q}, expected ${want@Q}"
  fi
}

# --- stand-ins ---------------------------------------------------------------

# A stand-in for gh: it appends its arguments and what it saw in its
# environment to FAKE_GH_LOG, serves files of FAKE_RELEASE for release
# download, and passes or fails attestation verify as FAKE_ATTEST says.
write_fake_gh() {
  cat >"${BIN_DIR}/gh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
{
  printf 'gh'
  printf ' %s' "$@"
  printf '\n'
  printf 'env api-token=%s gh-token=%s gh-host=%s\n' "${STATERADAR_API_TOKEN:+set}" "${GH_TOKEN:+set}" "${GH_HOST:-}"
} >>"${FAKE_GH_LOG}"
case "${1:-} ${2:-}" in
  "release download")
    if [[ "${FAKE_DOWNLOAD}" == "fail" ]]; then
      printf 'HTTP 404: Not Found\n' >&2
      exit 1
    fi
    shift 3
    dir=""
    patterns=()
    while [[ "$#" -gt 0 ]]; do
      case "${1}" in
        --pattern) patterns+=("${2}") ;;
        --dir) dir="${2}" ;;
        --repo) ;;
        *) exit 9 ;;
      esac
      shift 2
    done
    for pattern in "${patterns[@]}"; do
      if [[ -f "${FAKE_RELEASE}/${pattern}" ]]; then
        cp -- "${FAKE_RELEASE}/${pattern}" "${dir}/"
      fi
    done
    if [[ "${FAKE_DOWNLOAD}" == "extra" ]]; then
      printf 'extra\n' >"${dir}/extra.txt"
    fi
    # The named file becomes a symlink to the same content.
    for pattern in "${patterns[@]}"; do
      if [[ "${FAKE_DOWNLOAD}" == "link-archive" && "${pattern}" == *.tar.gz ]] ||
        [[ "${FAKE_DOWNLOAD}" == "link-sums" && "${pattern}" == *_checksums.txt ]]; then
        ln -sf "${FAKE_RELEASE}/${pattern}" "${dir}/${pattern}"
      fi
    done
    ;;
  "attestation verify")
    sum="$(sha256sum <"${3}")"
    printf 'verified %s\n' "${sum%% *}" >>"${FAKE_GH_LOG}"
    if [[ "${FAKE_ATTEST}" != "ok" ]]; then
      printf 'verification failed\n' >&2
      exit 1
    fi
    ;;
  *) exit 9 ;;
esac
FAKE
  chmod +x "${BIN_DIR}/gh"
}

# The stand-in binary inside the made-up archives: it appends its
# arguments, and whether STATERADAR_API_TOKEN is the test token, to
# STUB_LOG, prints STUB_REPORT and exits STUB_EXIT.
write_stub() {
  local dir="${1}"
  mkdir -p "${dir}"
  cat >"${dir}/stateradar" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
{
  printf 'run'
  printf ' [%s]' "$@"
  printf '\n'
  if [[ "${STATERADAR_API_TOKEN:-}" == "${STUB_TOKEN:-unset}" ]]; then printf 'token=match\n'; else printf 'token=other\n'; fi
} >>"${STUB_LOG}"
if [[ -n "${STUB_REPORT:-}" ]]; then
  cat -- "${STUB_REPORT}"
fi
exit "${STUB_EXIT:-0}"
STUB
  chmod +x "${dir}/stateradar"
  printf 'license\n' >"${dir}/LICENSE"
  printf 'readme\n' >"${dir}/README.md"
}

# make_release DIR [KIND]: release files of version V for the four tar.gz
# targets, with a checksums file listing the linux and darwin archives in
# the order the release does, so an archive's line sits between others.
# KIND changes the linux_amd64 archive: extra, dotted, symlink, missing,
# hardlink.
make_release() {
  local dir="${1}" kind="${2:-}" target members="${WORK_DIR}/members" variant
  mkdir -p "${dir}"
  # Each archive's README names its target, so no two archives share a hash.
  for target in darwin_amd64 darwin_arm64 linux_amd64 linux_arm64; do
    printf 'readme %s\n' "${target}" >"${members}/README.md"
    (cd "${members}" && tar -czf "${dir}/stateradar_${V}_${target}.tar.gz" LICENSE README.md stateradar)
  done
  variant="${WORK_DIR}/variant-${kind:-none}"
  case "${kind}" in
    "") ;;
    extra)
      cp -R "${members}" "${variant}"
      printf 'extra\n' >"${variant}/extra.txt"
      (cd "${variant}" && tar -czf "${dir}/stateradar_${V}_linux_amd64.tar.gz" LICENSE README.md stateradar extra.txt)
      ;;
    dotted)
      (cd "${members}" && tar -czf "${dir}/stateradar_${V}_linux_amd64.tar.gz" LICENSE README.md ./stateradar)
      ;;
    symlink)
      mkdir -p "${variant}"
      cp "${members}/LICENSE" "${members}/README.md" "${variant}/"
      ln -s /bin/sh "${variant}/stateradar"
      (cd "${variant}" && tar -czf "${dir}/stateradar_${V}_linux_amd64.tar.gz" LICENSE README.md stateradar)
      ;;
    missing)
      mkdir -p "${variant}"
      cp "${members}/LICENSE" "${members}/README.md" "${variant}/"
      printf 'other\n' >"${variant}/other"
      (cd "${variant}" && tar -czf "${dir}/stateradar_${V}_linux_amd64.tar.gz" LICENSE README.md other)
      ;;
    hardlink)
      mkdir -p "${variant}"
      cp "${members}/README.md" "${members}/stateradar" "${variant}/"
      ln "${variant}/stateradar" "${variant}/LICENSE"
      (cd "${variant}" && tar -czf "${dir}/stateradar_${V}_linux_amd64.tar.gz" LICENSE README.md stateradar)
      ;;
    *) die "make_release: unknown kind ${kind}" ;;
  esac
  (cd "${dir}" && sha256sum "stateradar_${V}_darwin_amd64.tar.gz" "stateradar_${V}_darwin_arm64.tar.gz" \
    "stateradar_${V}_linux_amd64.tar.gz" "stateradar_${V}_linux_arm64.tar.gz" >"stateradar_${V}_checksums.txt")
}

# release_with_sums NAME LINES...: a copy of the good release with these
# checksums lines; prints its directory.
release_with_sums() {
  local dir="${WORK_DIR}/release-${1}"
  shift
  cp -R "${WORK_DIR}/release-ok" "${dir}"
  printf '%s\n' "$@" >"${dir}/stateradar_${V}_checksums.txt"
  printf '%s\n' "${dir}"
}

# --- running the steps -------------------------------------------------------

# new_case NAME: a directory for one run of the action, with a state file,
# fake runner files and earlier content in GITHUB_ENV and GITHUB_PATH.
new_case() {
  CASE_DIR="${WORK_DIR}/case-${1}"
  mkdir -p "${CASE_DIR}/temp"
  printf '{"version": 4}\n' >"${CASE_DIR}/state.json"
  : >"${CASE_DIR}/install-output"
  : >"${CASE_DIR}/scan-output"
  : >"${CASE_DIR}/summary"
  : >"${CASE_DIR}/gh.log"
  : >"${CASE_DIR}/stub.log"
  printf 'KEEP=1\n' >"${CASE_DIR}/env"
  printf '/keep\n' >"${CASE_DIR}/path"
}

# install_step [VAR=VALUE...]: runs install.sh in CASE_DIR as the action's
# install step would, with the environment action.yml gives it; each
# VAR=VALUE replaces or adds one variable.
install_step() {
  env -i PATH="${BIN_DIR}:${PATH}" HOME="${CASE_DIR}" LC_ALL=C \
    RUNNER_TEMP="${CASE_DIR}/temp" RUNNER_OS=Linux RUNNER_ARCH=X64 GITHUB_SERVER_URL=https://github.com \
    GITHUB_OUTPUT="${CASE_DIR}/install-output" GITHUB_ENV="${CASE_DIR}/env" GITHUB_PATH="${CASE_DIR}/path" \
    GITHUB_STEP_SUMMARY="${CASE_DIR}/summary" GH_TOKEN=github-token STATERADAR_API_TOKEN= \
    INPUT_VERSION="${V}" INPUT_INSTALL_ONLY=false INPUT_PROJECT_ID=12 INPUT_API_TOKEN_SET=true \
    INPUT_STATE_FILE=state.json INPUT_FAIL_ON_DRIFT=true INPUT_TIMEOUT=15m \
    FAKE_GH_LOG="${CASE_DIR}/gh.log" FAKE_RELEASE="${WORK_DIR}/release-ok" FAKE_DOWNLOAD=ok FAKE_ATTEST=ok \
    "$@" bash "${ACTION_DIR}/install.sh"
}

# scan_step [VAR=VALUE...]: runs scan.sh in CASE_DIR after a successful
# install_step, with the binary and digest its outputs gave.
scan_step() {
  parse_outputs "${CASE_DIR}/install-output"
  env -i PATH="${BIN_DIR}:${PATH}" HOME="${CASE_DIR}" LC_ALL=C \
    RUNNER_TEMP="${CASE_DIR}/temp" RUNNER_OS=Linux RUNNER_ARCH=X64 GITHUB_SERVER_URL=https://github.com \
    GITHUB_OUTPUT="${CASE_DIR}/scan-output" GITHUB_ENV="${CASE_DIR}/env" GITHUB_PATH="${CASE_DIR}/path" \
    GITHUB_STEP_SUMMARY="${CASE_DIR}/summary" STATERADAR_API_TOKEN="${TOKEN}" \
    INPUT_PROJECT_ID=12 INPUT_STATE_FILE=state.json INPUT_API_URL= INPUT_FAIL_ON_DRIFT=true INPUT_TIMEOUT=15m \
    STATERADAR_BINARY="${OUTPUTS[binary]:-}" STATERADAR_BINARY_SHA256="${OUTPUTS[binary-sha256]:-}" \
    STUB_LOG="${CASE_DIR}/stub.log" STUB_TOKEN="${TOKEN}" STUB_REPORT="${FIXTURES}/completed.json" STUB_EXIT=0 \
    "$@" bash "${ACTION_DIR}/scan.sh"
}

# installed NAME: a new case whose install step passed.
installed() {
  new_case "${1}"
  run_in "${CASE_DIR}" install_step
  if [[ "${RUN_STATUS}" -ne 0 ]]; then
    fail "${1}: the install step failed: ${RUN_OUTPUT}"
  fi
}

expect_no_download() {
  local name="${1}"
  if [[ -s "${CASE_DIR}/gh.log" ]]; then
    fail "${name}: gh was called: $(<"${CASE_DIR}/gh.log")"
  fi
}

expect_no_binary() {
  local name="${1}" found
  found="$(find "${CASE_DIR}/temp" -path '*/bin/*' -print)"
  if [[ -n "${found}" ]]; then
    fail "${name}: a binary was unpacked: ${found}"
  fi
  parse_outputs "${CASE_DIR}/install-output"
  if [[ -n "${OUTPUTS[binary]:-}" ]]; then
    fail "${name}: the binary output was written"
  fi
}

expect_not_run() {
  local name="${1}"
  if [[ -s "${CASE_DIR}/stub.log" ]]; then
    fail "${name}: the binary ran: $(<"${CASE_DIR}/stub.log")"
  fi
}

# expect_untouched NAME: GITHUB_ENV and GITHUB_PATH hold only what they held
# before the step.
expect_untouched() {
  local name="${1}"
  expect_file "${name}: GITHUB_ENV" "${CASE_DIR}/env" $'KEEP=1\n'
  expect_file "${name}: GITHUB_PATH" "${CASE_DIR}/path" $'/keep\n'
}

# runner_sees TEXT: whether a line of TEXT, after leading white space,
# starts with "::" or holds "##[" anywhere, which the runner can take for a
# workflow command (a simpler model than the CLI's own tests use).
runner_sees() {
  local line
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "${line#"${line%%[![:space:]]*}"}" == ::* || "${line}" == *"##["* ]]; then
      return 0
    fi
  done <<<"${1}"
  return 1
}

# expect_neutral NAME: the step's log (RUN_OUTPUT) holds no workflow command
# and no hostile word, and neither do the files the wrapper writes outside
# the summary and the report, nor does any of them hold the token.
expect_neutral() {
  local name="${1}" word file
  # shellcheck disable=SC2310 # reason: runner_sees is a predicate
  if runner_sees "${RUN_OUTPUT}"; then
    fail "${name}: the log holds a line the runner can take for a workflow command: ${RUN_OUTPUT}"
  fi
  for word in "${HOSTILE_WORDS[@]}"; do
    if [[ "${RUN_OUTPUT}" == *"${word}"* ]]; then
      fail "${name}: the log holds server text (${word}): ${RUN_OUTPUT}"
    fi
    for file in install-output scan-output env path; do
      if grep -q -- "${word}" "${CASE_DIR}/${file}"; then
        fail "${name}: ${file} holds server text (${word})"
      fi
    done
  done
  for file in install-output scan-output env path summary gh.log; do
    if grep -q -- "${TOKEN}" "${CASE_DIR}/${file}"; then
      fail "${name}: ${file} holds the token"
    fi
  done
  if [[ "${RUN_OUTPUT}" == *"${TOKEN}"* ]]; then
    fail "${name}: the log holds the token"
  fi
}

# --- set-output.sh and sha256.sh ---------------------------------------------

test_set_output() {
  local file="${WORK_DIR}/set-output" check="${ACTION_DIR}/set-output.sh" first second
  printf 'earlier=kept\n' >"${file}"
  expect_ok "an output" "${WORK_DIR}" env GITHUB_OUTPUT="${file}" bash "${check}" exit-code 2
  expect_ok "a value with a line break" "${WORK_DIR}" env GITHUB_OUTPUT="${file}" bash "${check}" report-file $'a\nb=c\nd<<e'
  expect_outputs "outputs appended, a line break kept in its value" "${file}" earlier=kept exit-code=2 $'report-file=a\nb=c\nd<<e'
  first="$(sed -n '2p' "${file}")"
  second="$(sed -n '5p' "${file}")"
  if [[ ! "${first}" =~ ^exit-code\<\<ghadelimiter_[0-9a-f]{32}$ || "${first#*<<}" == "${second#*<<}" ]]; then
    fail "a random delimiter for each output: ${first@Q} and ${second@Q}"
  fi

  : >"${file}"
  expect_refused "a value that holds the delimiter prefix" "holds ghadelimiter_" "${WORK_DIR}" \
    env GITHUB_OUTPUT="${file}" bash "${check}" outcome $'x\nghadelimiter_0123\nscan-status=completed'
  expect_refused "a value that is the delimiter prefix" "holds ghadelimiter_" "${WORK_DIR}" \
    env GITHUB_OUTPUT="${file}" bash "${check}" outcome ghadelimiter_
  local name
  name="a$(printf '%62s' '' | tr ' ' 'b')"
  expect_ok "an output name of 63 characters" "${WORK_DIR}" env GITHUB_OUTPUT="${WORK_DIR}/output-63" bash "${check}" "${name}" value
  if [[ "$(<"${WORK_DIR}/output-63")" != "${name}<<ghadelimiter_"* ]]; then
    fail "an output name of 63 characters: the output was not written"
  fi
  for name in 'a=b' 'A' '' '-x' 'a b' $'a\nb' 'a<<b' "${name}c"; do
    expect_refused "output name ${name@Q}" "not an output name" "${WORK_DIR}" env GITHUB_OUTPUT="${file}" bash "${check}" "${name}" value
  done
  expect_refused "no GITHUB_OUTPUT" "GITHUB_OUTPUT is not set" "${WORK_DIR}" env -u GITHUB_OUTPUT bash "${check}" outcome x
  if [[ -s "${file}" ]]; then
    fail "a refused output was written: $(<"${file}")"
  fi
}

test_sha256() {
  local only="${WORK_DIR}/only-shasum" none="${WORK_DIR}/no-sha" file="${WORK_DIR}/members/stateradar" want shasum_path bash_path
  want="$(sha256sum <"${file}")"
  want="${want%% *}"
  expect_ok "sha256 with sha256sum" "${WORK_DIR}" bash "${ACTION_DIR}/sha256.sh" "${file}"
  [[ "${RUN_OUTPUT}" == "${want}" ]] || fail "sha256 with sha256sum: ${RUN_OUTPUT}"
  shasum_path="$(command -v shasum || true)"
  bash_path="$(command -v bash)"
  mkdir -p "${only}" "${none}"
  ln -s "${bash_path}" "${none}/bash"
  ln -s "${bash_path}" "${only}/bash"
  if [[ -n "${shasum_path}" ]]; then
    ln -s "${shasum_path}" "${only}/shasum"
    expect_ok "sha256 with shasum only" "${WORK_DIR}" env PATH="${only}" bash "${ACTION_DIR}/sha256.sh" "${file}"
    [[ "${RUN_OUTPUT}" == "${want}" ]] || fail "sha256 with shasum only: ${RUN_OUTPUT}"
  else
    log "skipped: sha256 with shasum only (no shasum on this host)"
  fi
  expect_refused "sha256 with neither tool" "sha256sum or shasum is required" "${WORK_DIR}" env PATH="${none}" bash "${ACTION_DIR}/sha256.sh" "${file}"
}

# --- install.sh ----------------------------------------------------------------

test_install_ok() {
  local archive sums binary digest want open
  installed ok
  archive="stateradar_${V}_linux_amd64.tar.gz"
  sums="stateradar_${V}_checksums.txt"
  parse_outputs "${CASE_DIR}/install-output"
  binary="${OUTPUTS[binary]:-}"
  if [[ "${binary}" != "${CASE_DIR}/temp/stateradar-cli."*/bin/stateradar || ! -f "${binary}" || ! -x "${binary}" ]]; then
    fail "install: the binary output is ${binary@Q}"
  else
    digest="$(sha256sum <"${binary}")"
    expect_outputs "install: outputs" "${CASE_DIR}/install-output" "binary=${binary}" "binary-sha256=${digest%% *}" "cli-version=${V}"
    if ! cmp -s "${binary}" "${WORK_DIR}/members/stateradar"; then
      fail "install: the unpacked binary is not the archive's"
    fi
  fi
  want="gh release download v${V} --repo genie-code/stateradar-cli --pattern ${archive} --pattern ${sums} --dir ${binary%/bin/stateradar}/download"
  want+=$'\nenv api-token= gh-token=set gh-host=github.com'
  digest="$(sha256sum <"${WORK_DIR}/release-ok/${archive}")"
  want+=$'\n'"gh attestation verify ${binary%/bin/stateradar}/download/${archive} --repo genie-code/stateradar-cli"
  want+=" --cert-identity https://github.com/genie-code/stateradar-cli/.github/workflows/release.yml@refs/tags/v${V} --deny-self-hosted-runners"
  want+=$'\nenv api-token= gh-token=set gh-host=github.com'
  want+=$'\n'"verified ${digest%% *}"
  if [[ "$(<"${CASE_DIR}/gh.log")" != "${want}" ]]; then
    fail "install: gh was called as $(<"${CASE_DIR}/gh.log"), expected ${want}"
  fi
  expect_not_run "install"
  expect_untouched "install"
  expect_neutral "install"
  open="$(find "${CASE_DIR}/temp" -maxdepth 1 -type d -name 'stateradar-cli.*' -perm /o+rwx)"
  if [[ -n "${open}" ]]; then
    fail "install: others have access to the install directory"
  fi
}

test_install_platforms() {
  local os arch target
  for target in "macOS ARM64 darwin_arm64" "macOS X64 darwin_amd64" "Linux ARM64 linux_arm64"; do
    read -r os arch target <<<"${target}"
    new_case "platform-${target}"
    expect_ok "install on ${os} ${arch}" "${CASE_DIR}" install_step RUNNER_OS="${os}" RUNNER_ARCH="${arch}"
    if ! grep -q -- "--pattern stateradar_${V}_${target}.tar.gz " "${CASE_DIR}/gh.log"; then
      fail "install on ${os} ${arch}: did not download the ${target} archive: $(<"${CASE_DIR}/gh.log")"
    fi
  done
  for target in "Windows|X64|RUNNER_OS" "Linux|X86|RUNNER_ARCH" "Linux|ARM|RUNNER_ARCH" "|X64|RUNNER_OS" "Linux||RUNNER_ARCH" "linux|X64|RUNNER_OS"; do
    IFS='|' read -r os arch target <<<"${target}"
    new_case "platform-refused"
    expect_refused "install on ${os:-no OS} ${arch:-no architecture}" "${target} is neither" "${CASE_DIR}" \
      install_step RUNNER_OS="${os}" RUNNER_ARCH="${arch}"
    expect_no_download "install on ${os} ${arch}"
  done
}

test_install_refusals() {
  local version name
  for version in "v${V}" 9.8 09.8.7 9.8.7-rc.0 9.8.7-foo.1 9.8.7-rc 9.8.7.1 --help -9.8.7 "${V};x" "${V}/../x" \
    "${V} " $'9.8.7\n' '' "\$(touch PWNED)" "../${V}"; do
    new_case version
    expect_refused "install, version ${version@Q}" "input version must be" "${CASE_DIR}" install_step INPUT_VERSION="${version}"
    expect_no_download "install, version ${version@Q}"
  done
  if [[ -e "${CASE_DIR}/PWNED" ]]; then
    fail "a version ran a command"
  fi

  new_case token
  expect_refused "install with the StateRadar token" "received STATERADAR_API_TOKEN" "${CASE_DIR}" install_step STATERADAR_API_TOKEN="${TOKEN}"
  expect_no_download "install with the StateRadar token"
  new_case gh-token
  expect_refused "install without GH_TOKEN" "GH_TOKEN is empty" "${CASE_DIR}" install_step GH_TOKEN=
  expect_no_download "install without GH_TOKEN"
  new_case server
  expect_refused "install on another GitHub host" "supports github.com only" "${CASE_DIR}" install_step GITHUB_SERVER_URL=https://github.example.com
  expect_no_download "install on another GitHub host"
  new_case runner-temp
  expect_refused "install without RUNNER_TEMP" "RUNNER_TEMP must name a directory" "${CASE_DIR}" install_step RUNNER_TEMP=
  expect_no_download "install without RUNNER_TEMP"
  new_case runner-temp-break
  mkdir -p "${CASE_DIR}/te"$'\n'"mp"
  expect_refused "install with a line break in RUNNER_TEMP" "RUNNER_TEMP holds a line break" "${CASE_DIR}" \
    install_step RUNNER_TEMP="${CASE_DIR}/te"$'\n'"mp"
  expect_no_download "install with a line break in RUNNER_TEMP"
  new_case install-only
  expect_refused "install-only neither true nor false" "input install-only must be" "${CASE_DIR}" install_step INPUT_INSTALL_ONLY=yes
  expect_no_download "install-only neither true nor false"
  new_case no-api-token
  expect_refused "a scan without api-token" "input api-token is empty" "${CASE_DIR}" install_step INPUT_API_TOKEN_SET=false
  expect_no_download "a scan without api-token"

  for name in "INPUT_STATE_FILE=state.json" "INPUT_PROJECT_ID=12" "INPUT_API_TOKEN_SET=true"; do
    new_case install-only-scan
    expect_refused "install-only with ${name%%=*}" "install-only: 'true' runs no scan" "${CASE_DIR}" \
      install_step INPUT_INSTALL_ONLY=true INPUT_STATE_FILE= INPUT_PROJECT_ID= INPUT_API_TOKEN_SET=false "${name}"
    expect_no_download "install-only with ${name%%=*}"
  done
}

# Each tool the install step checks for, taken away from PATH in turn: the
# step stops before gh is called. With all of them it installs.
test_install_tools() {
  local tools_dir="${WORK_DIR}/tools" tool missing target
  local -a needed=(bash env dirname chmod mkdir mktemp od tr wc sort ls tar gzip jq sha256sum cat cp)
  local -a checked=(gh tar jq od tr wc mktemp sort ls sha256sum)
  for missing in all "${checked[@]}"; do
    rm -rf "${tools_dir}"
    mkdir -p "${tools_dir}"
    for tool in "${needed[@]}" gh; do
      [[ "${tool}" != "${missing}" ]] || continue
      if [[ "${tool}" == "gh" ]]; then
        target="${BIN_DIR}/gh"
      else
        target="$(command -v "${tool}")"
      fi
      ln -s "${target}" "${tools_dir}/${tool}"
    done
    new_case "tools-${missing}"
    if [[ "${missing}" == "all" ]]; then
      expect_ok "install with every tool on PATH" "${CASE_DIR}" install_step PATH="${tools_dir}"
    elif [[ "${missing}" == "sha256sum" ]]; then
      expect_refused "install without sha256sum or shasum" "sha256sum or shasum is required" "${CASE_DIR}" install_step PATH="${tools_dir}"
      expect_no_download "install without sha256sum or shasum"
    else
      expect_refused "install without ${missing}" "${missing} is required on the runner" "${CASE_DIR}" install_step PATH="${tools_dir}"
      expect_no_download "install without ${missing}"
    fi
  done
}

test_install_only() {
  local binary
  new_case install-only-ok
  expect_ok "install-only" "${CASE_DIR}" install_step INPUT_INSTALL_ONLY=true INPUT_STATE_FILE= INPUT_PROJECT_ID= INPUT_API_TOKEN_SET=false \
    INPUT_FAIL_ON_DRIFT= INPUT_TIMEOUT=
  parse_outputs "${CASE_DIR}/install-output"
  binary="${OUTPUTS[binary]:-}"
  if [[ -z "${binary}" ]]; then
    fail "install-only: no binary output"
  fi
  expect_file "install-only: GITHUB_PATH" "${CASE_DIR}/path" "/keep"$'\n'"${binary%/stateradar}"$'\n'
  expect_file "install-only: GITHUB_ENV" "${CASE_DIR}/env" $'KEEP=1\n'
  if [[ "${OUTPUTS[cli-version]:-}" != "${V}" ]]; then
    fail "install-only: cli-version is ${OUTPUTS[cli-version]:-}"
  fi
  new_case install-only-no-path
  expect_refused "install-only without GITHUB_PATH" "GITHUB_PATH is not set" "${CASE_DIR}" \
    install_step INPUT_INSTALL_ONLY=true INPUT_STATE_FILE= INPUT_PROJECT_ID= INPUT_API_TOKEN_SET=false GITHUB_PATH=
  new_case scan-mode-path
  expect_ok "a scan leaves GITHUB_PATH alone" "${CASE_DIR}" install_step
  expect_untouched "a scan leaves GITHUB_PATH alone"
}

# install_refused NAME MESSAGE RELEASE_DIR [VAR=VALUE...]: the install step
# refuses with MESSAGE, and leaves no binary.
install_refused() {
  local name="${1}" message="${2}" release="${3}"
  shift 3
  new_case "${name// /-}"
  expect_refused "${name}" "${message}" "${CASE_DIR}" install_step FAKE_RELEASE="${release}" "$@"
  expect_no_binary "${name}"
  expect_not_run "${name}"
}

# sums_of_size SIZE LINE...: a checksums file of exactly SIZE bytes, its
# trailing newline included: the LINEs, then lines for made-up archives of
# other names; printed without the trailing newline, which
# release_with_sums adds.
sums_of_size() {
  local size="${1}" content line name rest
  shift
  content="$(printf '%s\n' "$@")"
  line="${1%%  *}"
  rest=$((size - ${#content} - 1))
  while ((rest > 300)); do
    content+=$'\n'"${line}  stateradar_fill_$(printf '%072d' "${rest}")"
    rest=$((size - ${#content} - 1))
  done
  # The last line: hash, two spaces, stateradar_, a name and the newline.
  name=$((rest - 1 - 64 - 2 - 11))
  content+=$'\n'"${line}  stateradar_$(printf '%*s' "${name}" '' | tr ' ' 'f')"
  printf '%s' "${content}"
}

# A tar that runs the real one and, when it unpacks, leaves one more file.
write_loose_tar() {
  local dir="${WORK_DIR}/loose-tar" real
  real="$(command -v tar)"
  mkdir -p "${dir}"
  cat >"${dir}/tar" <<LOOSE
#!/usr/bin/env bash
set -euo pipefail
"${real}" "\$@"
target=""
while [[ "\$#" -gt 0 ]]; do
  if [[ "\${1}" == "-C" ]]; then target="\${2}"; fi
  shift
done
if [[ -n "\${target}" ]]; then printf 'more\n' >"\${target}/more"; fi
LOOSE
  chmod +x "${dir}/tar"
}

test_install_verification() {
  local archive="stateradar_${V}_linux_amd64.tar.gz" sums="${WORK_DIR}/release-ok/stateradar_${V}_checksums.txt"
  local -a lines
  local own other dir content
  mapfile -t lines <"${sums}"
  own="${lines[2]}"
  other="${lines[0]}"
  [[ "${own}" == *"  ${archive}" ]] || die "the made-up checksums file does not list ${archive} third"

  install_refused "a failed download" "could not download" "${WORK_DIR}/release-ok" FAKE_DOWNLOAD=fail
  install_refused "an extra downloaded file" "the download holds other files" "${WORK_DIR}/release-ok" FAKE_DOWNLOAD=extra
  install_refused "a failed attestation" "did not verify" "${WORK_DIR}/release-ok" FAKE_ATTEST=fail

  dir="$(release_with_sums unlisted "${lines[0]}" "${lines[1]}" "${lines[3]}")"
  install_refused "an archive the checksums file does not list" "lists ${archive} 0 times" "${dir}"
  dir="$(release_with_sums twice "${lines[@]}" "${own}")"
  install_refused "an archive listed twice" "lists ${archive} 2 times" "${dir}"
  dir="$(release_with_sums wrong "${lines[0]}" "${lines[1]}" "${other%%  *}  ${archive}" "${lines[3]}")"
  install_refused "an archive whose line holds another hash" "does not match its line" "${dir}"
  # The archive's own hash on another archive's line does not count.
  dir="$(release_with_sums elsewhere "${own%%  *}  stateradar_${V}_darwin_amd64.tar.gz" "${lines[1]}" "${other%%  *}  ${archive}" "${lines[3]}")"
  install_refused "an archive whose hash sits on another line" "does not match its line" "${dir}"
  dir="$(release_with_sums upper "${lines[0]^^}" "${lines[1]}" "${own}" "${lines[3]}")"
  install_refused "a checksums line with an uppercase hash" "not a sha256 and an archive name" "${dir}"
  dir="$(release_with_sums one-space "${lines[0]}" "${lines[1]}" "${own/  / }" "${lines[3]}")"
  install_refused "a checksums line with one space" "not a sha256 and an archive name" "${dir}"
  dir="$(release_with_sums crlf "${lines[0]}" "${lines[1]}" "${own}"$'\r' "${lines[3]}")"
  install_refused "a checksums line ending in a carriage return" "not a sha256 and an archive name" "${dir}"
  content="$(sums_of_size 65536 "${lines[@]}")"
  dir="$(release_with_sums at-limit "${content}")"
  new_case sums-at-limit
  expect_ok "a checksums file of exactly 65536 bytes" "${CASE_DIR}" install_step FAKE_RELEASE="${dir}"
  content="$(sums_of_size 65537 "${lines[@]}")"
  dir="$(release_with_sums big "${content}")"
  install_refused "a checksums file of 65537 bytes" "is larger than 65536 bytes" "${dir}"

  install_refused "a downloaded archive that is a symlink" "${archive} is not a regular file" "${WORK_DIR}/release-ok" FAKE_DOWNLOAD=link-archive
  install_refused "a downloaded checksums file that is a symlink" "stateradar_${V}_checksums.txt is not a regular file" "${WORK_DIR}/release-ok" FAKE_DOWNLOAD=link-sums
  # A tar that unpacks more than it was asked to, which GNU tar does not
  # do; the check after unpacking is the guard for one that would.
  new_case loose-tar
  expect_refused "a tar that unpacks another file" "unpacking ${archive} left other files than stateradar" "${CASE_DIR}" \
    install_step FAKE_RELEASE="${WORK_DIR}/release-ok" PATH="${WORK_DIR}/loose-tar:${BIN_DIR}:${PATH}"
  parse_outputs "${CASE_DIR}/install-output"
  if [[ -n "${OUTPUTS[binary]:-}" ]]; then
    fail "a tar that unpacks another file: the binary output was written"
  fi

  # The archive's line still matches (make_release writes it), the members
  # are wrong.
  for kind in extra dotted missing; do
    make_release "${WORK_DIR}/release-${kind}" "${kind}"
    install_refused "an archive with members ${kind}" "holds other files than LICENSE, README.md and stateradar" "${WORK_DIR}/release-${kind}"
  done
  make_release "${WORK_DIR}/release-symlink" symlink
  new_case symlink-member
  expect_refused "an archive whose stateradar is a symlink" "the unpacked stateradar is not a regular file" "${CASE_DIR}" install_step FAKE_RELEASE="${WORK_DIR}/release-symlink"
  parse_outputs "${CASE_DIR}/install-output"
  if [[ -n "${OUTPUTS[binary]:-}" ]]; then
    fail "an archive whose stateradar is a symlink: the binary output was written"
  fi
  make_release "${WORK_DIR}/release-hardlink" hardlink
  new_case hardlink-member
  expect_refused "an archive whose stateradar is a hard link" "could not unpack stateradar from ${archive}" "${CASE_DIR}" install_step FAKE_RELEASE="${WORK_DIR}/release-hardlink"
  parse_outputs "${CASE_DIR}/install-output"
  if [[ -n "${OUTPUTS[binary]:-}" ]]; then
    fail "an archive whose stateradar is a hard link: the binary output was written"
  fi
}

# --- scan.sh and report.sh -------------------------------------------------------

# scan_case NAME FIXTURE EXIT [VAR=VALUE...]: installs, then runs the scan
# step with the stand-in printing FIXTURE and exiting EXIT; the step must
# exit EXIT too.
scan_case() {
  local name="${1}" fixture="${2}" code="${3}"
  shift 3
  installed "scan-${name// /-}"
  run_in "${CASE_DIR}" scan_step STUB_REPORT="${fixture}" STUB_EXIT="${code}" "$@"
  if [[ "${RUN_STATUS}" -ne "${code}" ]]; then
    fail "${name}: the step exited ${RUN_STATUS}, the CLI ${code}: ${RUN_OUTPUT}"
  fi
}

# read_report_file: sets REPORT_FILE to the report-file output of the scan
# step.
read_report_file() {
  parse_outputs "${CASE_DIR}/scan-output"
  REPORT_FILE="${OUTPUTS[report-file]:-}"
}

test_scan_results() {
  local report summary code open size
  scan_case "completed" "${FIXTURES}/completed.json" 0
  read_report_file
  report="${REPORT_FILE}"
  expect_outputs "completed: outputs" "${CASE_DIR}/scan-output" exit-code=0 "report-file=${report}" scan-id=41 \
    scan-status=completed outcome=completed drifted-count=0 total-resources=12 findings-total=0
  if [[ "${report}" != "${CASE_DIR}/temp/stateradar-report."*/report.json ]] || ! cmp -s "${report}" "${FIXTURES}/completed.json"; then
    fail "completed: the report file ${report@Q} is not the CLI's output"
  fi
  open="$(find "${CASE_DIR}/temp" -maxdepth 1 -type d -name 'stateradar-report.*' -perm /o+rwx)"
  if [[ -n "${open}" ]]; then
    fail "completed: others have access to the report directory"
  fi
  if [[ "$(<"${CASE_DIR}/stub.log")" != $'run [scan] [--wait] [--format] [json] [--timeout] [15m] [--project] [12] [--fail-on-drift] [--] [state.json]\ntoken=match' ]]; then
    fail "completed: the CLI ran as $(<"${CASE_DIR}/stub.log")"
  fi
  expect_output "completed: log" "stateradar scan exited 0: outcome completed, scan 41 completed, 0 drifted of 12 resources"
  # With no backticks in the values, the fence is the shortest, three.
  if [[ "$(grep -cx '```' "${CASE_DIR}/summary" || true)" -ne 2 ]] || grep -q '^````' "${CASE_DIR}/summary"; then
    fail "completed: the fence is not three backticks: $(<"${CASE_DIR}/summary")"
  fi
  expect_neutral "completed"
  expect_untouched "completed"

  scan_case "drift" "${FIXTURES}/drift.json" 2
  read_report_file
  expect_outputs "drift: outputs" "${CASE_DIR}/scan-output" exit-code=2 "report-file=${REPORT_FILE}" scan-id=41 \
    scan-status=completed outcome=drift_found drifted-count=3 total-resources=12 findings-total=3
  summary="$(<"${CASE_DIR}/summary")"
  if [[ "${summary}" != *$'- medium aws_s3_bucket logs: modified\n    versioning: Enabled -> Suspended\n- critical aws_iam_role ci: modified\n'*$'\n- low aws_instance web: missing\n    existence: (none) -> absent\n'* ]]; then
    fail "drift: the summary does not list the records in the report's order: ${summary}"
  fi
  if [[ "${summary}" != *"stateradar scan exited 2: outcome drift_found, scan 41 completed."* ]]; then
    fail "drift: the summary heading: ${summary}"
  fi

  scan_case "failed" "${FIXTURES}/failed.json" 3
  read_report_file
  expect_outputs "failed: outputs" "${CASE_DIR}/scan-output" exit-code=3 "report-file=${REPORT_FILE}" scan-id=41 \
    scan-status=failed outcome=failed drifted-count=0 total-resources=12
  if [[ "$(<"${CASE_DIR}/summary")" != *"scan 41: failed (interrupted)"* ]]; then
    fail "failed: the summary: $(<"${CASE_DIR}/summary")"
  fi

  scan_case "findings error" "${FIXTURES}/findings-error.json" 1
  read_report_file
  expect_outputs "findings error: outputs" "${CASE_DIR}/scan-output" exit-code=1 "report-file=${REPORT_FILE}" scan-id=41 \
    scan-status=completed outcome=error drifted-count=1 total-resources=12
  expect_neutral "findings error"
  if [[ "$(<"${CASE_DIR}/summary")" != *'could not be read: name\u000a::error::forged after a line break'* ]]; then
    fail "findings error: the summary: $(<"${CASE_DIR}/summary")"
  fi

  # Exit 1 before any report, as after a usage, network or API error.
  : >"${WORK_DIR}/empty"
  scan_case "no report" "${WORK_DIR}/empty" 1
  read_report_file
  expect_outputs "no report: outputs" "${CASE_DIR}/scan-output" exit-code=1 "report-file=${REPORT_FILE}"
  expect_output "no report: log" "stateradar scan exited 1 and wrote no report this action could read"
  if [[ "$(<"${CASE_DIR}/summary")" != *"stateradar scan exited 1 and wrote no report this action could read"* ]]; then
    fail "no report: the summary: $(<"${CASE_DIR}/summary")"
  fi

  # Two JSON documents, each one a report the action would read alone.
  cat "${FIXTURES}/completed.json" "${FIXTURES}/drift.json" >"${WORK_DIR}/two.json"
  scan_case "two reports" "${WORK_DIR}/two.json" 2
  read_report_file
  expect_outputs "two reports: outputs" "${CASE_DIR}/scan-output" exit-code=2 "report-file=${REPORT_FILE}"
  expect_output "two reports: log" "stateradar scan exited 2 and wrote no report this action could read"

  # A report of exactly the 128 MiB the action reads, then one a byte over,
  # as valid JSON followed by spaces, so only the size bound refuses it.
  cp "${FIXTURES}/completed.json" "${WORK_DIR}/large.json"
  size="$(wc -c <"${WORK_DIR}/large.json")"
  head -c "$((134217728 - size))" /dev/zero | tr '\0' ' ' >>"${WORK_DIR}/large.json"
  scan_case "a report of 128 MiB" "${WORK_DIR}/large.json" 0
  read_report_file
  expect_outputs "a report of 128 MiB: outputs" "${CASE_DIR}/scan-output" exit-code=0 "report-file=${REPORT_FILE}" scan-id=41 \
    scan-status=completed outcome=completed drifted-count=0 total-resources=12 findings-total=0
  rm -f -- "${REPORT_FILE}"
  printf ' ' >>"${WORK_DIR}/large.json"
  scan_case "a report over 128 MiB" "${WORK_DIR}/large.json" 0
  read_report_file
  expect_outputs "a report over 128 MiB: outputs" "${CASE_DIR}/scan-output" exit-code=0 "report-file=${REPORT_FILE}"
  expect_output "a report over 128 MiB: log" "stateradar scan exited 0 and wrote no report this action could read"
  rm -f -- "${WORK_DIR}/large.json" "${REPORT_FILE}"

  # Every exit code is passed on, and the report still read.
  for code in 0 1 2 3 130 255; do
    scan_case "exit ${code}" "${FIXTURES}/completed.json" "${code}"
    read_report_file
    expect_outputs "exit ${code}: outputs" "${CASE_DIR}/scan-output" "exit-code=${code}" "report-file=${REPORT_FILE}" scan-id=41 \
      scan-status=completed outcome=completed drifted-count=0 total-resources=12 findings-total=0
  done
  scan_case "exit 1 with no summary file" "${FIXTURES}/completed.json" 1 GITHUB_STEP_SUMMARY="${WORK_DIR}"
  installed "scan-unwritable-summary"
  expect_refused "exit 0 with no summary file" "could not be written" "${CASE_DIR}" scan_step GITHUB_STEP_SUMMARY="${WORK_DIR}"
  scan_case "fail-on-drift false" "${FIXTURES}/completed.json" 0 INPUT_FAIL_ON_DRIFT=false INPUT_TIMEOUT=1h \
    INPUT_API_URL=https://stateradar.example.com
  if [[ "$(<"${CASE_DIR}/stub.log")" != $'run [scan] [--wait] [--format] [json] [--timeout] [1h] [--project] [12] [--api-url] [https://stateradar.example.com] [--] [state.json]\ntoken=match' ]]; then
    fail "fail-on-drift false: the CLI ran as $(<"${CASE_DIR}/stub.log")"
  fi
}

test_scan_hostile() {
  local summary fence body longest line count
  scan_case "hostile" "${FIXTURES}/hostile.json" 2
  read_report_file
  expect_outputs "hostile: outputs" "${CASE_DIR}/scan-output" exit-code=2 "report-file=${REPORT_FILE}" scan-id=41 \
    scan-status=completed outcome=drift_found drifted-count=12 total-resources=12 findings-total=12
  expect_neutral "hostile"
  expect_untouched "hostile"
  summary="$(<"${CASE_DIR}/summary")"
  if LC_ALL=C grep -q $'[\x01-\x08\x0b-\x1f\x7f]' "${CASE_DIR}/summary" ||
    grep -qF -e $'\xe2\x80\xa8' -e $'\xe2\x80\xae' -e $'\xc2\x9b' "${CASE_DIR}/summary"; then
    fail "hostile: the summary holds a raw control, separator or bidirectional character"
  fi
  if [[ "${summary}" != *$'\n- name\\u000a::error::forged after a line break '* ||
    "${summary}" != *'esc \u001b[31mred\u001b[0m bell \u0007'* || "${summary}" != *'bidi \u202eforged\u202c'* ]]; then
    fail "hostile: the summary does not show the escaped values: ${summary}"
  fi
  # The fence: the first and the last line of backticks only, the same, and
  # longer than any run of backticks between them.
  fence="$(grep -m 1 -E '^`+$' "${CASE_DIR}/summary")" || fence=""
  count="$(grep -cxF -- "${fence:-none}" "${CASE_DIR}/summary" || true)"
  body="$(grep -vxF -- "${fence:-none}" "${CASE_DIR}/summary")"
  longest="$(grep -oE '`+' <<<"${body}" | awk '{ if (length($0) > max) max = length($0) } END { print max + 0 }')"
  if [[ "${count}" -ne 2 || "${longest}" -lt 8 || "${#fence}" -le "${longest}" ]]; then
    fail "hostile: the fence ${fence@Q} appears ${count} times and the longest run of backticks inside is ${longest}"
  fi
  while IFS= read -r line; do
    if [[ "${line}" == ::* ]]; then
      fail "hostile: a summary line starts with ::: ${line}"
    fi
  done <<<"${summary}"

  scan_case "text report" "${FIXTURES}/hostile.txt" 2
  read_report_file
  expect_outputs "text report: outputs" "${CASE_DIR}/scan-output" exit-code=2 "report-file=${REPORT_FILE}"
  expect_neutral "text report"
  expect_untouched "text report"
  if grep -q -e forged -e boom "${CASE_DIR}/summary"; then
    fail "text report: the summary quotes the text"
  fi

  scan_case "unknown values" "${FIXTURES}/unknown.json" 2
  read_report_file
  expect_outputs "unknown values: outputs" "${CASE_DIR}/scan-output" exit-code=2 "report-file=${REPORT_FILE}" \
    scan-status=unknown outcome=unknown findings-total=7
  expect_neutral "unknown values"
  expect_output "unknown values: log" "outcome unknown, scan unknown unknown"

  # At the digit bounds: 15 digits for the scan id, 12 for the counts.
  scan_case "numbers at the bounds" "${FIXTURES}/bounds.json" 2
  read_report_file
  expect_outputs "numbers at the bounds: outputs" "${CASE_DIR}/scan-output" exit-code=2 "report-file=${REPORT_FILE}" \
    scan-id=999999999999999 scan-status=completed outcome=drift_found drifted-count=999999999999 findings-total=999999999999
  scan_case "numbers over the bounds" "${FIXTURES}/bounds-over.json" 2
  read_report_file
  expect_outputs "numbers over the bounds: outputs" "${CASE_DIR}/scan-output" exit-code=2 "report-file=${REPORT_FILE}" \
    scan-status=completed outcome=drift_found total-resources=999999999999
}

# A report with 1000 records in an order no sort gives, 30 changes each on
# the first 25, and long values of characters the summary escapes, made from
# drift.json so it keeps the writer's shape.
test_scan_bounds() {
  local many="${WORK_DIR}/many.json" summary listed want size widest
  jq '(.findings.records[0]) as $r
    | ("\u2028`\u001b" * 200) as $long
    | .findings.records = [range(0; 1000) as $i | ($i * 7 % 1000) as $n
        | $r | .resource_name = ("r" + ($n | tostring) + $long)
        | if $i < 25 then .changes = [range(0; 30) | {field: ("f" + tostring + $long), change_type: "modified", expected: $long, actual: $long}] else . end]
    | .findings.total = 1234' "${FIXTURES}/drift.json" >"${many}"
  scan_case "many records" "${many}" 2
  summary="$(<"${CASE_DIR}/summary")"
  size="$(wc -c <"${CASE_DIR}/summary")"
  listed="$(grep -c '^- ' "${CASE_DIR}/summary" || true)"
  want="$(jq -r '.findings.records[:20][] | .resource_name | .[:4] | gsub("[^r0-9]"; "")' "${many}" | paste -sd ' ')"
  local got
  got="$(grep '^- ' "${CASE_DIR}/summary" | sed -E 's/^- [a-z]+ [a-z_0-9]+ (r[0-9]+).*/\1/' | paste -sd ' ')"
  if [[ "${listed}" -ne 20 || "${got}" != "${want}" ]]; then
    fail "many records: listed ${listed}: ${got}, expected the first 20 in the report's order: ${want}"
  fi
  if [[ "${summary}" != *"detected drift records of the project: 1234; 20 of the 1000 in the report listed here"* ||
    "$(grep -c '^    and 25 more fields$' "${CASE_DIR}/summary" || true)" -ne 20 ]]; then
    fail "many records: the summary does not say what it left out"
  fi
  if ((size >= 1048576 / 2)); then
    fail "many records: the summary is ${size} bytes, more than half of the 1 MiB a step may write"
  fi
  if [[ "$(grep -c '^    f' "${CASE_DIR}/summary" || true)" -ne 100 ]]; then
    fail "many records: not 5 changes for each of the 20 records"
  fi
  widest="$(awk '{ if (length($0) > max) max = length($0) } END { print max + 0 }' "${CASE_DIR}/summary")"
  if grep -q $'\xe2\x80\xa8' "${CASE_DIR}/summary" || [[ "${widest}" -gt 3000 ]]; then
    fail "many records: a value is not cut or not escaped"
  fi
}

# state_file_case NUMBER VALUE MESSAGE: the install and the scan step refuse
# the state-file VALUE with MESSAGE. A VALUE that could name a file is
# created as one first, so only the guard named by MESSAGE can refuse it.
state_file_case() {
  local number="${1}" value="${2}" message="${3}" step
  for step in install scan; do
    if [[ "${step}" == "install" ]]; then
      new_case "state-${number}"
    else
      installed "scan-state-${number}"
    fi
    if [[ -n "${value}" && "${value}" != "missing.json" && "${value}" != "." ]]; then
      cp "${CASE_DIR}/state.json" "${CASE_DIR}/${value}"
    fi
    expect_refused "${step}, state-file ${value@Q}" "${message}" "${CASE_DIR}" "${step}_step" INPUT_STATE_FILE="${value}"
    if [[ "${step}" == "install" ]]; then
      expect_no_download "install, state-file ${value@Q}"
    else
      expect_not_run "scan, state-file ${value@Q}"
    fi
  done
}

test_scan_refusals() {
  local value first number=0
  for value in "-" "--fail-on-drift" "-x"; do
    number=$((number + 1))
    state_file_case "${number}" "${value}" "not '-' or anything else that starts with '-'"
  done
  for value in $'state.json\n' "state.json"$'\r' $'a\nb.json'; do
    number=$((number + 1))
    state_file_case "${number}" "${value}" "input state-file must not hold a line break"
  done
  state_file_case empty "" "input state-file is empty"
  state_file_case missing missing.json "input state-file does not name a readable regular file"
  state_file_case directory . "input state-file does not name a readable regular file"
  installed scan-dash-file
  cp "${CASE_DIR}/state.json" "${CASE_DIR}/-x"
  expect_ok "scan, state-file ./-x" "${CASE_DIR}" scan_step INPUT_STATE_FILE=./-x
  first="$(head -n 1 "${CASE_DIR}/stub.log")"
  if [[ "${first}" != *" [--] [./-x]" ]]; then
    fail "scan, state-file ./-x: the CLI ran as $(<"${CASE_DIR}/stub.log")"
  fi

  for value in 0 abc "" 12x -1 12345678901234567890 1234567890123456789012; do
    installed "scan-project"
    expect_refused "scan, project-id ${value@Q}" "input project-id" "${CASE_DIR}" scan_step INPUT_PROJECT_ID="${value}"
    expect_not_run "scan, project-id ${value@Q}"
  done
  for value in 0s 15 1h30m -1s "15m;x" 15M "" 1d 123456s 012s; do
    installed "scan-timeout"
    expect_refused "scan, timeout ${value@Q}" "input timeout" "${CASE_DIR}" scan_step INPUT_TIMEOUT="${value}"
    expect_not_run "scan, timeout ${value@Q}"
  done
  for value in yes "" TRUE; do
    installed "scan-fail-on-drift"
    expect_refused "scan, fail-on-drift ${value@Q}" "input fail-on-drift" "${CASE_DIR}" scan_step INPUT_FAIL_ON_DRIFT="${value}"
    expect_not_run "scan, fail-on-drift ${value@Q}"
  done

  for value in 9223372036854775807:99999s 1:1s 7:59m; do
    installed "scan-bounds"
    expect_ok "scan, project-id ${value%%:*} and timeout ${value#*:}" "${CASE_DIR}" scan_step INPUT_PROJECT_ID="${value%%:*}" INPUT_TIMEOUT="${value#*:}"
    first="$(head -n 1 "${CASE_DIR}/stub.log")"
    if [[ "${first}" != *" [--timeout] [${value#*:}] [--project] [${value%%:*}] "* ]]; then
      fail "scan, project-id ${value%%:*} and timeout ${value#*:}: the CLI ran as ${first}"
    fi
  done

  installed scan-no-token
  expect_refused "scan without the token" "input api-token is empty" "${CASE_DIR}" scan_step STATERADAR_API_TOKEN=
  expect_not_run "scan without the token"

  installed scan-changed-binary
  parse_outputs "${CASE_DIR}/install-output"
  printf '\n' >>"${OUTPUTS[binary]}"
  expect_refused "scan with a binary changed after the install" "changed since the install step verified it" "${CASE_DIR}" scan_step
  expect_not_run "scan with a binary changed after the install"
  installed scan-no-digest
  expect_refused "scan without the binary's digest" "gave no sha256" "${CASE_DIR}" scan_step STATERADAR_BINARY_SHA256=
  expect_not_run "scan without the binary's digest"
  installed scan-link
  parse_outputs "${CASE_DIR}/install-output"
  ln -s "${OUTPUTS[binary]}" "${CASE_DIR}/temp/stateradar-link"
  expect_refused "scan with a symlink to the binary" "the binary of the install step is missing" "${CASE_DIR}" \
    scan_step STATERADAR_BINARY="${CASE_DIR}/temp/stateradar-link"
  expect_not_run "scan with a symlink to the binary"
  installed scan-directory
  mkdir -p "${CASE_DIR}/temp/stateradar-dir"
  expect_refused "scan with a directory for the binary" "the binary of the install step is missing" "${CASE_DIR}" \
    scan_step STATERADAR_BINARY="${CASE_DIR}/temp/stateradar-dir"
  installed scan-runner-temp-break
  mkdir -p "${CASE_DIR}/te"$'\n'"mp"
  expect_refused "scan with a line break in RUNNER_TEMP" "RUNNER_TEMP holds a line break" "${CASE_DIR}" \
    scan_step RUNNER_TEMP="${CASE_DIR}/te"$'\n'"mp"
  expect_not_run "scan with a line break in RUNNER_TEMP"
  installed scan-outside
  parse_outputs "${CASE_DIR}/install-output"
  cp "${OUTPUTS[binary]}" "${WORK_DIR}/outside-binary"
  expect_refused "scan with a binary outside RUNNER_TEMP" "the binary of the install step is missing" "${CASE_DIR}" \
    scan_step STATERADAR_BINARY="${WORK_DIR}/outside-binary"
  expect_not_run "scan with a binary outside RUNNER_TEMP"
}

# The characters summary.jq escapes (e) and their neighbors, which it keeps
# (l): both edges of each range of unsafe, one character inside where the
# range has one, and the character just outside each end. escapes.json holds
# each as "a<character>b", the expected and actual value of a change named
# U+XXXX.
readonly ESCAPE_PROBES=(
  0000:e 000B:e 001F:e 0020:l 007E:l 007F:e 0080:e 0085:e 009B:e 009F:e 00A0:l
  00AC:l 00AD:e 00AE:l 061B:l 061C:e 061D:l 180D:l 180E:e 180F:l
  200A:l 200B:e 200D:e 200E:e 200F:e 2010:l
  2027:l 2028:e 2029:e 202A:e 202E:e 202F:l
  205F:l 2060:e 2066:e 2069:e 206F:e 2070:l
  FEFE:l FEFF:e FF00:l FFF8:l FFF9:e FFFA:e FFFB:e FFFC:l
)

test_scan_escapes() {
  local probe code class character hex line nuls
  scan_case "escapes" "${FIXTURES}/escapes.json" 2
  expect_neutral "escapes"
  for probe in "${ESCAPE_PROBES[@]}"; do
    code="${probe%:*}"
    class="${probe#*:}"
    hex="$(tr 'A-F' 'a-f' <<<"${code}")"
    character=""
    # A shell variable cannot hold NUL; it is looked for after the loop.
    if [[ "${code}" != "0000" ]]; then
      character="$(jq -rn --argjson c "$((16#${code}))" '[$c] | implode')"
    fi
    if [[ "${class}" == "e" ]]; then
      line="    U+${code}: a\\u${hex}b -> a\\u${hex}b"
      if [[ -n "${character}" ]] && grep -qF -- "${character}" "${CASE_DIR}/summary"; then
        fail "escapes: U+${code} appears raw in the summary"
      fi
    else
      line="    U+${code}: a${character}b -> a${character}b"
    fi
    if ! grep -qxF -- "${line}" "${CASE_DIR}/summary"; then
      fail "escapes: the summary lacks the line ${line@Q}"
    fi
  done
  nuls="$(tr -cd '\000' <"${CASE_DIR}/summary" | wc -c)"
  if [[ "${nuls}" -ne 0 ]]; then
    fail "escapes: the summary holds ${nuls} NUL characters"
  fi
}

# More failed and unsupported types than the summary lists, more reasons
# than it lists, in an order no sort gives; a value at the cut length and
# one a character over it.
test_scan_types() {
  local block i size n120 d120 x118
  scan_case "types" "${FIXTURES}/types.json" 2
  block="failed types:"
  for ((i = 0; i < 20; i++)); do
    block+=$'\n'"  t$((i * 7 % 23)): q0, q3, q6, q2, q5"
  done
  block+=$'\n'"  and 3 more failed types"$'\n'"unsupported types:"
  for ((i = 0; i < 20; i++)); do
    block+=$'\n'"  u$((i * 5 % 22))"
  done
  block+=$'\n'"  and 2 more unsupported types"
  if [[ "$(<"${CASE_DIR}/summary")" != *$'\n'"${block}"$'\n'* ]]; then
    fail "types: the summary does not hold the expected type lists: $(<"${CASE_DIR}/summary")"
  fi
  n120="$(printf '%120s' '' | tr ' ' 'n')"
  d120="$(printf '%120s' '' | tr ' ' 'd')"
  x118="$(printf '%118s' '' | tr ' ' 'x')"
  if ! grep -qxF -- "    cut: ${x118}\\u0007y... -> ${x118}\\u0007y..." "${CASE_DIR}/summary"; then
    fail "types: a value is not cut to 120 characters before its characters are escaped: $(<"${CASE_DIR}/summary")"
  fi
  if ! grep -qxF -- "- low aws_s3_bucket ${n120}: ${d120}..." "${CASE_DIR}/summary"; then
    fail "types: a value of 120 characters is not kept whole, or one of 121 not cut to 120: $(<"${CASE_DIR}/summary")"
  fi
  size="$(wc -c <"${CASE_DIR}/summary")"
  if ((size > 4096)); then
    fail "types: the summary is ${size} bytes, more than 4096"
  fi
}

# --- version references ----------------------------------------------------------

test_version_references() {
  local check="${ROOT}/scripts/check-version-references.sh" action="${ROOT}/action.yml" v="${ACTION_VERSION}"
  local gitlab="${ROOT}/examples/gitlab-ci/stateradar.gitlab-ci.yml" doc="${ROOT}/docs/github-action.md" file
  expect_ok "the version references of the README, the docs and the GitLab template" "${WORK_DIR}" \
    "${check}" "${action}" "${ROOT}/README.md" "${ROOT}"/docs/*.md "${gitlab}"

  file="$(meta_case doc-ok "${doc}" "genie-code/stateradar-cli@v${v}" \
    "genie-code/stateradar-cli@v${v}. Also genie-code/stateradar-cli@v0, genie-code/stateradar-cli@vX.Y.Z and genie-code/stateradar-cli@v${v}.")"
  expect_ok "a doc with a major tag, a placeholder and a period" "${WORK_DIR}" "${check}" "${action}" "${file}"
  file="$(meta_case doc-old "${doc}" "genie-code/stateradar-cli@v${v}" "genie-code/stateradar-cli@v0.1.9")"
  expect_refused "a doc naming another release" "genie-code/stateradar-cli@v0.1.9, not @v${v}" "${WORK_DIR}" "${check}" "${action}" "${file}"
  file="$(meta_case doc-rc "${doc}" "genie-code/stateradar-cli@v${v}" "genie-code/stateradar-cli@v${v}-rc.1")"
  expect_refused "a doc naming a pre-release of the release" "genie-code/stateradar-cli@v${v}-rc.1, not @v${v}" "${WORK_DIR}" "${check}" "${action}" "${file}"
  file="$(meta_case doc-short "${doc}" "genie-code/stateradar-cli@v${v}" "genie-code/stateradar-cli@v0.2")"
  expect_refused "a doc naming a version that is not one" "genie-code/stateradar-cli@v0.2 is not a release version" "${WORK_DIR}" "${check}" "${action}" "${file}"
  file="$(meta_case readme-old "${ROOT}/README.md" "genie-code/stateradar-cli@vX.Y.Z" "genie-code/stateradar-cli@v9.9.9")"
  expect_refused "a README naming another release" "genie-code/stateradar-cli@v9.9.9, not @v${v}" "${WORK_DIR}" "${check}" "${action}" "${file}"

  file="$(meta_case action-other "${action}" "    default: '${v}'" "    default: '9.9.9'")"
  expect_refused "an action.yml at another version than the docs" "genie-code/stateradar-cli@v${v}, not @v9.9.9" "${WORK_DIR}" "${check}" "${file}" "${doc}"

  file="$(meta_case gitlab-old "${gitlab}" "  STATERADAR_CLI_VERSION: v${v}" "  STATERADAR_CLI_VERSION: v0.1.9")"
  expect_refused "a GitLab template at another release" "STATERADAR_CLI_VERSION: v0.1.9, not" "${WORK_DIR}" "${check}" "${action}" "${file}"
  file="$(meta_case gitlab-none "${gitlab}" "  STATERADAR_CLI_VERSION: v${v}" "  OTHER: v${v}")"
  expect_refused "a GitLab template without the variable" "0 STATERADAR_CLI_VERSION: lines, expected one" "${WORK_DIR}" "${check}" "${action}" "${file}"
  file="$(meta_case gitlab-two "${gitlab}" "  STATERADAR_CLI_VERSION: v${v}" "  STATERADAR_CLI_VERSION: v${v}"$'\n'"  STATERADAR_CLI_VERSION: v${v}")"
  expect_refused "a GitLab template with the variable twice" "2 STATERADAR_CLI_VERSION: lines, expected one" "${WORK_DIR}" "${check}" "${action}" "${file}"
  file="$(meta_case gitlab-unquoted "${gitlab}" "  STATERADAR_CLI_VERSION: v${v}" "  STATERADAR_CLI_VERSION: ${v}")"
  expect_refused "a GitLab template without the v" "STATERADAR_CLI_VERSION: ${v}, not" "${WORK_DIR}" "${check}" "${action}" "${file}"
}

# --- the real binary -------------------------------------------------------------

test_real_binary() {
  local dist="${1}" version="${2}" arch runner_arch release="${WORK_DIR}/release-real"
  local system machine
  system="$(uname -s)"
  machine="$(uname -m)"
  if [[ "${system}" != "Linux" ]]; then
    log "skipped: the real binary (this host does not run linux)"
    return 0
  fi
  case "${machine}" in
    x86_64) arch=amd64 runner_arch=X64 ;;
    aarch64 | arm64) arch=arm64 runner_arch=ARM64 ;;
    *)
      log "skipped: the real binary (this host is neither amd64 nor arm64)"
      return 0
      ;;
  esac
  mkdir -p "${release}"
  cp "${dist}/stateradar_${version}_linux_${arch}.tar.gz" "${release}/stateradar_${V}_linux_${arch}.tar.gz"
  (cd "${release}" && sha256sum "stateradar_${V}_linux_${arch}.tar.gz" >"stateradar_${V}_checksums.txt")
  new_case real
  expect_ok "the real archive installs" "${CASE_DIR}" install_step FAKE_RELEASE="${release}" RUNNER_ARCH="${runner_arch}"
  cp "${CASE_DIR}/state.json" "${CASE_DIR}/-state.json"
  # Nothing listens on port 1, so the upload fails at once and the CLI exits
  # 1 before any report exists; the CLI parsed every argument first.
  run_in "${CASE_DIR}" scan_step INPUT_STATE_FILE=./-state.json INPUT_API_URL=http://127.0.0.1:1 INPUT_TIMEOUT=30s
  if [[ "${RUN_STATUS}" -ne 1 || "${RUN_OUTPUT}" != *"uploading the state"* ]]; then
    fail "the real binary: exited ${RUN_STATUS}, expected 1 after reading the state: ${RUN_OUTPUT}"
  fi
  read_report_file
  expect_outputs "the real binary: outputs" "${CASE_DIR}/scan-output" exit-code=1 "report-file=${REPORT_FILE}"
  expect_neutral "the real binary"
}

# --- check-action-metadata.sh ----------------------------------------------------

# meta_case NAME SOURCE OLD NEW: a copy of SOURCE with OLD replaced by NEW;
# prints its path.
meta_case() {
  local name="${1}" source="${2}" old="${3}" new="${4}" content file
  file="${WORK_DIR}/meta-${name}/$(basename "${source}")"
  mkdir -p "${file%/*}"
  content="$(<"${source}")"
  if [[ "${content}" != *"${old}"* ]]; then
    fail "metadata case ${name}: ${source##*/} does not hold ${old@Q}"
  fi
  printf '%s\n' "${content/"${old}"/"${new}"}" >"${file}"
  printf '%s\n' "${file}"
}

test_metadata() {
  local image="${1}" check="${ROOT}/scripts/check-action-metadata.sh" action="${ROOT}/action.yml" file
  local post="${ROOT}/examples/github-actions/post-apply.yml" nightly="${ROOT}/examples/github-actions/nightly.yml"
  expect_ok "the reviewed action.yml and examples" "${WORK_DIR}" "${check}" "${action}" "${image}" "${post}" "${nightly}"
  expect_output "action.yml as committed: every row" "action.yml matches the 15 rows of the reviewed shape"

  # One changed copy for each row of the table, refused by that row.
  file="$(meta_case top-level "${action}" $'\ninputs:\n' $'\nbranding:\n  color: blue\ninputs:\n')"
  expect_refused "a top-level key more" "the top-level keys is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case runs "${action}" '  using: composite' $'  using: composite\n  pre: setup.sh')"
  expect_refused "a key more under runs" "the runs without their steps is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case step-id "${action}" '      id: scan' '      id: run')"
  expect_refused "a step with another id" "the ids of the steps is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case install-name "${action}" '    - name: Install the StateRadar CLI' '    - name: Install the CLI')"
  expect_refused "an install step with another name" "the install step is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case input-description "${action}" '    description: The StateRadar address' '    description: 5 #')"
  expect_refused "an input whose description is not text" "the inputs without a description is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  # shellcheck disable=SC2016 # reason: the ${{ }} expressions must stay literal
  file="$(meta_case output-value "${action}" '    value: ${{ steps.scan.outputs.outcome }}' '    value: ${{ steps.scan.outputs.scan-status }}')"
  expect_refused "an output with another value" "the outputs is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case output-description "${action}" '    description: The CLI version that was installed' '    description: 5 #')"
  expect_refused "an output whose description is not text" "the outputs without a description is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case version-number "${action}" "    default: '${ACTION_VERSION}'" '    default: 2')"
  expect_refused "a version default that is a number" "the type of the version default is" "${WORK_DIR}" "${check}" "${file}" "${image}"

  # shellcheck disable=SC2016 # reason: the ${{ }} expressions must stay literal
  file="$(meta_case token-in-install "${action}" "        STATERADAR_API_TOKEN: ''" '        STATERADAR_API_TOKEN: ${{ inputs.api-token }}')"
  expect_refused "the token in the install step" "the env of the install step is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case token-dropped "${action}" "        STATERADAR_API_TOKEN: ''"$'\n' '')"
  expect_refused "the install step without its empty token" "the env of the install step is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  # shellcheck disable=SC2016 # reason: as above
  file="$(meta_case token-renamed "${action}" '        STATERADAR_API_TOKEN: ${{ inputs.api-token }}' '        API_TOKEN: ${{ inputs.api-token }}')"
  expect_refused "the token under another name in the scan step" "the env of the scan step is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case no-if "${action}" "      if: inputs.install-only == 'false'"$'\n' '')"
  expect_refused "a scan step without if:" "the if: of the scan step is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case continue "${action}" '      id: install' $'      id: install\n      continue-on-error: true')"
  expect_refused "an install step with continue-on-error" "the steps with continue-on-error is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case uses "${action}" '      id: install' $'      id: install\n      uses: actions/setup-go@v6')"
  expect_refused "a step that uses an action" "the steps that use an action is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case extra-step "${action}" $'  steps:\n' $'  steps:\n    - id: setup\n      uses: actions/setup-go@v6\n')"
  expect_refused "a third step" "the ids of the steps is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case token-default "${action}" "  api-token:"$'\n' "  api-token:"$'\n'"    default: x"$'\n')"
  expect_refused "an api-token with a default" "the inputs and their defaults is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  # shellcheck disable=SC2016 # reason: the step's run text must stay literal
  file="$(meta_case run-changed "${action}" 'bash "${GITHUB_ACTION_PATH}/action/scan.sh"' 'bash "${GITHUB_ACTION_PATH}/action/scan.sh" || true')"
  expect_refused "a scan step whose failure is ignored" "the scan step is" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case quoted "${action}" "    default: '0." '    default: "0.')"
  file="$(meta_case quoted-end "${file}" "'"$'\n  install-only:' '"'$'\n  install-only:')"
  expect_refused "a double-quoted version default" "cannot read the version default" "${WORK_DIR}" "${check}" "${file}" "${image}"
  file="$(meta_case duplicate "${action}" '      id: install' $'      id: install\n      id: install')"
  expect_refused "a duplicated key" "has duplicated keys or merge keys" "${WORK_DIR}" "${check}" "${file}" "${image}"

  file="$(meta_case old-ref "${nightly}" 'genie-code/stateradar-cli@v' 'genie-code/stateradar-cli@v0.0.1-rc.1+')"
  expect_refused "an example at another version" "not genie-code/stateradar-cli@v" "${WORK_DIR}" "${check}" "${action}" "${image}" "${file}"
  file="$(meta_case unknown-input "${nightly}" "          fail-on-drift: 'false'" "          fail-on-drift: 'false'"$'\n'"          token: x")"
  expect_refused "an example with an undeclared input" "does not declare: token" "${WORK_DIR}" "${check}" "${action}" "${image}" "${file}"
  # shellcheck disable=SC2016 # reason: the ${{ }} expression must stay literal
  file="$(meta_case literal-token "${nightly}" '          api-token: ${{ secrets.STATERADAR_API_TOKEN }}' '          api-token: sr_literal')"
  expect_refused "an example with a literal token" "is not a \${{ secrets.NAME }} expression" "${WORK_DIR}" "${check}" "${action}" "${image}" "${file}"
  file="$(meta_case no-use "${nightly}" 'uses: genie-code/stateradar-cli@' 'uses: example/other@')"
  expect_refused "an example that does not use the action" "no step uses" "${WORK_DIR}" "${check}" "${action}" "${image}" "${file}"
  # shellcheck disable=SC2016 # reason: the positional parameters belong to the inner bash
  expect_refused "a symlinked action.yml" "must be a regular file" "${WORK_DIR}" \
    bash -c 'ln -sf "$1" "$2/action-link.yml" && "$3" "$2/action-link.yml" "$4"' _ "${action}" "${WORK_DIR}" "${check}" "${image}"
}

# --- wiring ----------------------------------------------------------------------

# The Makefile runs these checks; a recipe that stops calling one would
# otherwise pass unnoticed.
test_wiring() {
  local image="${1}" plan want containers
  run_in "${ROOT}" env -u MAKEFLAGS -u GNUMAKEFLAGS -u MAKEFILES make -n actionlint lint shellcheck release-check action-check isolation-check test-isolated run-isolated
  plan="${RUN_OUTPUT}"$'\n'
  for want in \
    "./scripts/check-workflow-expressions.sh .github/workflows/ci.yml .github/workflows/release.yml action.yml examples/github-actions/*.yml"$'\n' \
    "./scripts/check-action-metadata.sh action.yml ${image} examples/github-actions/*.yml"$'\n' \
    "./scripts/check-version-references.sh action.yml README.md docs/*.md examples/gitlab-ci/stateradar.gitlab-ci.yml"$'\n' \
    "./scripts/check-spelling.sh"$'\n' \
    "-color examples/github-actions/*.yml" \
    "--rcfile=.shellcheckrc scripts/*.sh action/*.sh" \
    "--mount type=bind,source=./action,target=/mnt/action,readonly" \
    "./scripts/test-action.sh dist " \
    "./scripts/check-isolation.sh ${image}"$'\n' \
    "./scripts/run-isolated.sh go test -race -count=1 ./..."$'\n' \
    "./scripts/run-isolated.sh ./scripts/with-fake-api.sh"$'\n'; do
    if [[ "${plan}" != *"${want}"* ]]; then
      fail "the Makefile does not run '${want%$'\n'}'"
    fi
  done
  # On Docker's default network a container adds an interface to this machine,
  # whose network the checks must not disturb.
  containers="$(grep -E '^docker (run|create|build) ' <<<"${plan}")" || fail "make -n shows no container, so their networks were not checked"
  while IFS= read -r want; do
    if [[ "${want}" != *" --network none "* ]]; then
      fail "the Makefile starts a container without --network none: ${want}"
    fi
  done <<<"${containers}"
  run_in "${ROOT}" grep -c $'^\t./scripts/test-action.sh dist ' Makefile
  if [[ "${RUN_OUTPUT}" != "2" ]]; then
    fail "the Makefile runs test-action.sh ${RUN_OUTPUT} times, expected in release-check and action-check"
  fi
}

# What ci-local.sh runs, seen by a stand-in for make: the proof of the
# isolation first, the tests as test-isolated and never as test, every other
# job by its own name, and none with the variable that turns the sandbox off
# on a runner GitHub hosts. The other stand-ins are for tools it only looks
# for, or asks for a version.
test_local_ci() {
  local dir="${WORK_DIR}/local-ci" bin="${WORK_DIR}/local-ci-bin" tool go_version got want=""
  mkdir -p "${dir}/scripts" "${dir}/.github/workflows" "${bin}"
  cp "${ROOT}/scripts/ci-local.sh" "${dir}/scripts/"
  cp "${ROOT}/.github/workflows/ci.yml" "${dir}/.github/workflows/"
  git init --quiet "${dir}"
  git -C "${dir}" add .
  git -C "${dir}" -c user.name=test -c user.email=test@example.com commit --quiet --message test
  go_version="$(sed -nE "s/^ +go-version: '([0-9.]+)'.*/\\1/p" "${ROOT}/.github/workflows/ci.yml" | sort -u)"
  for tool in docker bwrap; do
    printf '#!/bin/sh\n' >"${bin}/${tool}"
  done
  printf '#!/bin/sh\necho go%s\n' "${go_version}" >"${bin}/go"
  cat >"${bin}/make" <<'STAND_IN'
#!/bin/sh
echo "$* RUNNER_ENVIRONMENT=${RUNNER_ENVIRONMENT-unset}" >>"${0%/*}/made"
[ "$1" != "${FAILING_TARGET:-}" ]
STAND_IN
  chmod +x "${bin}"/*
  expect_ok "ci-local.sh with a stand-in for make" "${dir}" \
    env PATH="${bin}:${PATH}" GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=github-hosted scripts/ci-local.sh
  for tool in isolation-check actionlint lint release-check shellcheck test-isolated vuln; do
    want+="${tool} RUNNER_ENVIRONMENT=unset"$'\n'
  done
  got="$(cat -- "${bin}/made")"$'\n'
  if [[ "${got}" != "${want}" ]]; then
    fail "ci-local.sh ran make ${got//$'\n'/, }expected ${want//$'\n'/, }"
  fi
  for tool in isolation-check test-isolated; do
    expect_refused "ci-local.sh when make ${tool} fails" "make ${tool} failed" "${dir}" \
      env PATH="${bin}:${PATH}" FAILING_TARGET="${tool}" scripts/ci-local.sh
  done
}

# Constructs bash 3.2 does not have, which the macOS runner images run the
# action's scripts with.
test_bash32() {
  local found
  found="$(grep -nE 'mapfile|readarray|declare -[A-Za-z]*[An]|local -[A-Za-z]*[An]|\$\{[A-Za-z_][A-Za-z0-9_]*(,,?|\^\^?|@[QEPAaKk])\}|inherit_errexit|\[\[ -v |&>>|\|&|;;&|coproc|wait -n|\$\{[A-Za-z_]+\[-1\]\}' "${ACTION_DIR}"/*.sh || true)"
  CASES=$((CASES + 1))
  if [[ -n "${found}" ]]; then
    fail "action/ uses constructs bash 3.2 does not have: ${found}"
  fi
}

# The cases that run inside the sandbox, whose tree is at /src.
sandboxed_cases() {
  local dist="${1}" version="${2}" image="${3}"
  [[ "${ROOT}" == "/src" || ("${GITHUB_ACTIONS:-}" == "true" && "${RUNNER_ENVIRONMENT:-}" == "github-hosted") ]] ||
    die "these cases run only through scripts/run-sandboxed.sh"
  dist="$(cd "${dist}" && pwd)"
  BIN_DIR="${WORK_DIR}/bin"
  mkdir -p "${BIN_DIR}"
  write_fake_gh
  write_loose_tar
  write_stub "${WORK_DIR}/members"
  make_release "${WORK_DIR}/release-ok"

  test_set_output
  test_sha256
  test_install_ok
  test_install_platforms
  test_install_refusals
  test_install_tools
  test_install_only
  test_install_verification
  test_scan_results
  test_scan_hostile
  test_scan_bounds
  test_scan_escapes
  test_scan_types
  test_scan_refusals
  test_real_binary "${dist}" "${version}"
  test_version_references
  test_wiring "${image}"
  test_local_ci
  test_bash32
}

main() {
  local sandboxed="" what="action metadata"
  if [[ "${1:-}" == "--sandboxed" ]]; then
    sandboxed=1
    what="action"
    shift
  fi
  [[ "$#" -eq 3 ]] || die "usage: scripts/test-action.sh DIST VERSION YQ_IMAGE"
  ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  ACTION_DIR="${ROOT}/action"
  FIXTURES="${ROOT}/internal/report/testdata/action"
  ACTION_VERSION="$("${ROOT}/scripts/action-version.sh" <"${ROOT}/action.yml")"
  trap cleanup EXIT
  WORK_DIR="$(mktemp -d)"
  if [[ -n "${sandboxed}" ]]; then
    sandboxed_cases "$@"
  else
    "${ROOT}/scripts/run-sandboxed.sh" bash scripts/test-action.sh --sandboxed "$@"
    test_metadata "${3}"
  fi

  if [[ "${FAILURES}" -ne 0 ]]; then
    die "${FAILURES} case(s) failed"
  fi
  log "all ${CASES} ${what} cases passed"
}

main "$@"
