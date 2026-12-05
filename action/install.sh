#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# The install step of the action (action.yml). It checks the inputs and the
# runner, downloads the CLI release archive of INPUT_VERSION for this
# runner's OS and architecture and the release's checksums file into a
# directory of its own under RUNNER_TEMP, and checks the archive in this
# order: its line in the checksums file, its GitHub artifact attestation
# (signed by this repository's release workflow at the version's tag, on a
# GitHub-hosted runner, as README.md "Release archive" verifies it), and the
# names it holds. Only then does it unpack the one member stateradar, by
# name. Nothing from the download runs in this step, and the step must not
# hold the StateRadar API token, which it refuses.
#
# Outputs: binary (the unpacked binary's path), binary-sha256 (its sha256,
# which the scan step checks before it runs the binary) and cli-version.
# With install-only 'true' the binary's directory is also added to
# GITHUB_PATH, for the later steps of the job.
#
# Environment: the INPUT_* variables action.yml sets, GH_TOKEN (the job's
# github.token, for gh), and the runner's RUNNER_TEMP, RUNNER_OS,
# RUNNER_ARCH, GITHUB_SERVER_URL, GITHUB_OUTPUT and GITHUB_PATH.
#
# Written for bash 3.2, the bash of the macOS runner images.
#
# Requires: bash 3.2+, gh, tar with gzip, jq (for the scan step), sha256sum
# or shasum, od, tr, wc, mktemp, sort and ls.
set -euo pipefail
export LC_ALL=C

readonly REPOSITORY="genie-code/stateradar-cli"
readonly RELEASE_WORKFLOW="https://github.com/genie-code/stateradar-cli/.github/workflows/release.yml"
readonly SUMS_LINE='^([0-9a-f]{64})  (stateradar_[A-Za-z0-9._-]+)$'
readonly MAX_SUMS_BYTES=65536
readonly MEMBERS=$'LICENSE\nREADME.md\nstateradar'

ACTION_DIR=""
VERSION=""
TARGET=""
WORK=""
EXPECTED_DIGEST=""

log() {
  printf 'stateradar action: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

check_runner() {
  [[ -n "${RUNNER_TEMP:-}" && "${RUNNER_TEMP}" == /* && -d "${RUNNER_TEMP}" ]] ||
    die "RUNNER_TEMP must name a directory; run this action in a GitHub Actions job"
  case "${RUNNER_TEMP}" in
    *$'\n'* | *$'\r'*) die "RUNNER_TEMP holds a line break" ;;
    *) ;;
  esac
  [[ -n "${GITHUB_OUTPUT:-}" ]] || die "GITHUB_OUTPUT is not set; run this action in a GitHub Actions job"
  [[ "${GITHUB_SERVER_URL:-}" == "https://github.com" ]] ||
    die "this action supports github.com only; GitHub Enterprise Server and other hosts are not supported"
}

# The token belongs to the scan step only: this step runs gh and tar on a
# download that is not verified yet.
refuse_api_token() {
  [[ -z "${STATERADAR_API_TOKEN:-}" ]] || die "the install step received STATERADAR_API_TOKEN; it must hold no StateRadar token, so nothing was downloaded"
  unset STATERADAR_API_TOKEN
}

# Sets TARGET to the release's name for this runner, before anything is
# downloaded.
check_platform() {
  local os arch
  case "${RUNNER_OS:-}" in
    Linux) os="linux" ;;
    macOS) os="darwin" ;;
    *) die "this action runs on Linux and macOS runners only; RUNNER_OS is neither, so nothing was downloaded" ;;
  esac
  case "${RUNNER_ARCH:-}" in
    X64) arch="amd64" ;;
    ARM64) arch="arm64" ;;
    *) die "this action runs on X64 and ARM64 runners only; RUNNER_ARCH is neither, so nothing was downloaded" ;;
  esac
  TARGET="${os}_${arch}"
}

check_tools() {
  local tool
  for tool in gh tar jq od tr wc mktemp sort ls; do
    command -v "${tool}" >/dev/null || die "${tool} is required on the runner"
  done
  command -v sha256sum >/dev/null || command -v shasum >/dev/null || die "sha256sum or shasum is required on the runner"
  [[ -n "${GH_TOKEN:-}" ]] || die "GH_TOKEN is empty; gh needs the job's github.token to download and verify the release"
}

download() {
  local archive="${1}" sums="${2}" found want
  mkdir "${WORK}/download" "${WORK}/bin"
  gh release download "v${VERSION}" --repo "${REPOSITORY}" --pattern "${archive}" --pattern "${sums}" --dir "${WORK}/download" >&2 ||
    die "could not download ${archive} and ${sums} from release v${VERSION} of ${REPOSITORY}"
  found="$(ls -A "${WORK}/download")" || die "could not list the download directory"
  want="$(printf '%s\n' "${archive}" "${sums}" | sort)" || die "could not sort the expected file names"
  [[ "${found}" == "${want}" ]] || die "the download holds other files than ${archive} and ${sums}"
  [[ -f "${WORK}/download/${archive}" && ! -L "${WORK}/download/${archive}" ]] || die "${archive} is not a regular file"
  [[ -f "${WORK}/download/${sums}" && ! -L "${WORK}/download/${sums}" ]] || die "${sums} is not a regular file"
}

# Sets EXPECTED_DIGEST to the sha256 the checksums file gives the archive.
# Every line must be a sha256 and an archive name, and the archive must be
# listed exactly once.
read_expected_digest() {
  local file="${1}" archive="${2}" size line count=0
  size="$(wc -c <"${file}")" || die "could not read the size of the checksums file"
  size="${size//[[:space:]]/}"
  [[ "${size}" =~ ^[0-9]+$ ]] || die "could not read the size of the checksums file"
  ((size <= MAX_SUMS_BYTES)) || die "the checksums file is larger than ${MAX_SUMS_BYTES} bytes"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ${SUMS_LINE} ]] || die "the checksums file holds a line that is not a sha256 and an archive name"
    if [[ "${BASH_REMATCH[2]}" == "${archive}" ]]; then
      EXPECTED_DIGEST="${BASH_REMATCH[1]}"
      count=$((count + 1))
    fi
  done <"${file}"
  [[ "${count}" -eq 1 ]] || die "the checksums file lists ${archive} ${count} times, expected once"
}

check_checksum() {
  local path="${1}" sums="${2}" archive actual
  archive="${path##*/}"
  read_expected_digest "${sums}" "${archive}"
  actual="$(bash "${ACTION_DIR}/sha256.sh" "${path}")" || die "could not compute the sha256 of ${archive}"
  [[ "${actual}" == "${EXPECTED_DIGEST}" ]] || die "${archive} does not match its line in the checksums file, so it was not unpacked"
}

check_attestation() {
  local path="${1}"
  gh attestation verify "${path}" --repo "${REPOSITORY}" \
    --cert-identity "${RELEASE_WORKFLOW}@refs/tags/v${VERSION}" \
    --deny-self-hosted-runners >&2 ||
    die "the attestation of ${path##*/} did not verify against the release workflow at v${VERSION}, so it was not unpacked"
}

# The archive must hold exactly the files a release archive holds; only the
# binary is unpacked, by name, into an empty directory, which must then hold
# that one regular file.
unpack() {
  local path="${1}" listing names entries binary="${WORK}/bin/stateradar"
  listing="$(tar -tzf "${path}")" || die "could not list ${path##*/}"
  names="$(printf '%s\n' "${listing}" | sort)" || die "could not sort the names in ${path##*/}"
  [[ "${names}" == "${MEMBERS}" ]] || die "${path##*/} holds other files than LICENSE, README.md and stateradar, so it was not unpacked"
  tar -xzf "${path}" -C "${WORK}/bin" stateradar || die "could not unpack stateradar from ${path##*/}"
  entries="$(ls -A "${WORK}/bin")" || die "could not list the unpacked files"
  [[ "${entries}" == "stateradar" ]] || die "unpacking ${path##*/} left other files than stateradar"
  [[ -f "${binary}" && ! -L "${binary}" ]] || die "the unpacked stateradar is not a regular file"
  chmod 0755 "${binary}"
}

write_outputs() {
  local binary="${WORK}/bin/stateradar" digest
  digest="$(bash "${ACTION_DIR}/sha256.sh" "${binary}")" || die "could not compute the sha256 of the unpacked binary"
  bash "${ACTION_DIR}/set-output.sh" binary "${binary}"
  bash "${ACTION_DIR}/set-output.sh" binary-sha256 "${digest}"
  bash "${ACTION_DIR}/set-output.sh" cli-version "${VERSION}"
  if [[ "${INPUT_INSTALL_ONLY:-}" == "true" ]]; then
    [[ -n "${GITHUB_PATH:-}" ]] || die "GITHUB_PATH is not set; run this action in a GitHub Actions job"
    printf '%s\n' "${WORK}/bin" >>"${GITHUB_PATH}"
  fi
}

main() {
  local archive sums
  ACTION_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  check_runner
  refuse_api_token
  bash "${ACTION_DIR}/inputs.sh" install
  VERSION="${INPUT_VERSION:-}"
  check_platform
  check_tools
  # gh would otherwise take the host from GH_HOST or its configuration.
  export GH_HOST="github.com" GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1

  archive="stateradar_${VERSION}_${TARGET}.tar.gz"
  sums="stateradar_${VERSION}_checksums.txt"
  WORK="$(mktemp -d "${RUNNER_TEMP}/stateradar-cli.XXXXXXXX")" || die "could not make a directory under RUNNER_TEMP"
  chmod 0700 "${WORK}"
  download "${archive}" "${sums}"
  check_checksum "${WORK}/download/${archive}" "${WORK}/download/${sums}"
  check_attestation "${WORK}/download/${archive}"
  unpack "${WORK}/download/${archive}"
  write_outputs
  log "installed stateradar ${VERSION} (${TARGET}): ${archive} matched the release's checksums file and its attestation by the release workflow at v${VERSION}"
}

main "$@"
