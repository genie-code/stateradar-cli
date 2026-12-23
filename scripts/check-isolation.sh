#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Proves that scripts/run-isolated.sh and scripts/run-sandboxed.sh isolate
# what they run, and that their checks (scripts/isolated-entry.sh) refuse a
# container that is not isolated. make ci-local runs it first.
#
# A probe tries to open a connection to a literal address, prints its
# environment and lists its files. In an ordinary container, and directly on
# this machine, given the throwaway tree and variables made here, it reaches a
# listener on that address and prints the planted files and values; those are
# the controls without which a refusal would prove nothing. Through the two
# scripts, with the same address, tree and variables, it must be refused by
# the kernel and print none of them. No name is resolved and no other host is
# involved: the listener is a container on this machine.
#
# Usage: scripts/check-isolation.sh IMAGE
#   IMAGE  an image with sh, ip and sleep (the Makefile passes its pinned
#          YQ_IMAGE), to change a network the entry must then refuse
#
# Requires: bash 4.4+, git, docker (daemon running, its containers reachable
# from this machine, as on Linux), and what the two scripts require.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'check-isolation: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit

readonly LABEL="stateradar-isolated"
readonly RUN_ID="check-$$-${RANDOM}"
readonly LISTENER="stateradar-isolated-listener-${RUN_ID}"
readonly PORT=8080
readonly LISTENER_TIMEOUT_SECONDS=20
# In every value and every file the probe must not see.
readonly CANARY="isolation-canary"
# Files they must not get, planted in the throwaway tree.
readonly WITHHELD=(.env .ENV .env.local prod.env app.env.json .envrc .envrc.local "sub dir/.env" "conf.env/settings" ignored.txt "nested/inner")
# Files they must get. The line break is in a name, as git allows.
readonly COPIED=(env.example go.mod probe.sh "sub dir/plain file" $'line\nbreak' -dash untracked.txt environment.go)

SCRIPTS_DIR=""
WORK_DIR=""
IMAGE=""
ROUTE_IMAGE=""
FAILURES=0
CASES=0
RUN_STATUS=0
RUN_OUTPUT=""

log() {
  printf 'check-isolation: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

fail() {
  log "FAIL $*"
  FAILURES=$((FAILURES + 1))
}

cleanup() {
  trap '' TERM INT HUP
  local ids=()
  local listed
  if [[ -z "${WORK_DIR}" ]]; then
    return 0
  fi
  if ! listed="$(docker ps --all --quiet --filter "label=${LABEL}=${RUN_ID}")"; then
    log "could not list the containers of this run (label ${LABEL}=${RUN_ID})"
  elif [[ -n "${listed}" ]]; then
    mapfile -t ids <<<"${listed}"
    docker rm --force --volumes "${ids[@]}" >/dev/null || log "could not remove the containers ${ids[*]}"
  fi
  rm -rf "${WORK_DIR}" || log "could not remove ${WORK_DIR}"
}

# Runs a command, keeping its exit status and its output.
run() {
  CASES=$((CASES + 1))
  RUN_STATUS=0
  RUN_OUTPUT="$("$@" 2>&1)" || RUN_STATUS=$?
}

expect_output() {
  if [[ "${RUN_OUTPUT}" != *"${2}"* ]]; then
    fail "${1}: the output lacks '${2}': ${RUN_OUTPUT}"
  fi
}

expect_no_output() {
  if [[ "${RUN_OUTPUT}" == *"${2}"* ]]; then
    fail "${1}: the output holds '${2}': ${RUN_OUTPUT}"
  fi
}

expect_refused() {
  local name="${1}" message="isolated-entry: not isolated: ${2}"
  if [[ "${RUN_STATUS}" -eq 0 ]]; then
    fail "${name}: the command ran"
  fi
  expect_output "${name}" "${message}"
  expect_no_output "${name}" "the command ran"
}

# The throwaway tree: a git repository with the probe, the files to copy and
# the files to withhold, one of the latter tracked and one in a repository of
# its own, plus a symlink out of it.
make_tree() {
  local tree="${1}" file
  mkdir -p "${tree}/sub dir" "${tree}/conf.env"
  git init --quiet "${tree}"
  git init --quiet "${tree}/nested"
  for file in "${WITHHELD[@]}"; do
    printf 'SECRET=%s-file\n' "${CANARY}" >"${tree}/${file}"
  done
  for file in "${COPIED[@]}"; do
    printf 'copied\n' >"${tree}/${file}"
  done
  printf 'ignored.txt\n' >"${tree}/.gitignore"
  printf 'module example.com/isolation\n\ngo 1.26\n' >"${tree}/go.mod"
  printf '%s-target\n' "${CANARY}" >"${WORK_DIR}/outside"
  ln -s "${WORK_DIR}/outside" "${tree}/link"
  printf 'deleted\n' >"${tree}/deleted"
  cat >"${tree}/probe.sh" <<'PROBE'
if exec 3<>"/dev/tcp/${1}/${2}"; then
  read -r -t 5 answer <&3
  printf 'answer: %s\n' "${answer}"
fi
env | sed 's/^/variable: /'
tr '\0' '\n' </proc/1/environ
printf 'uid: %s\n' "$(id -u)"
find . -name .git -prune -o ! -type d -print0 | while IFS= read -r -d '' file; do
  printf 'file: %q\n' "${file}"
  cat -- "${file}"
done
PROBE
  git -C "${tree}" add --force -- .env deleted probe.sh go.mod
  rm "${tree}/deleted"
}

start_listener() {
  # shellcheck disable=SC2016 # reason: the variables are perl's
  docker run --detach --name "${LISTENER}" --label "${LABEL}=${RUN_ID}" --network bridge \
    --read-only --cap-drop ALL --security-opt no-new-privileges --user 65534:65534 \
    --entrypoint perl "${IMAGE}" -MIO::Socket::INET -e '
      my $listener = IO::Socket::INET->new(LocalPort => $ARGV[0], Listen => 5, ReuseAddr => 1) or die "cannot listen: $!";
      while (my $client = $listener->accept) { print $client "reached\n"; close $client }
    ' "${PORT}" >/dev/null
}

# The control for the container: an ordinary one, with the tree itself
# mounted and a canary passed on, reaches the listener and shows what must
# not leak.
check_container_control() {
  local address="${1}" tree="${2}" elapsed
  for ((elapsed = 0; elapsed < LISTENER_TIMEOUT_SECONDS; elapsed++)); do
    run docker run --rm --label "${LABEL}=${RUN_ID}" --network bridge --env "AWS_SECRET_ACCESS_KEY=${CANARY}-value" \
      --mount "type=bind,source=${tree},target=/src,readonly" --workdir /src --entrypoint bash "${IMAGE}" probe.sh "${address}" "${PORT}"
    if [[ "${RUN_OUTPUT}" == *"answer: reached"* ]]; then
      expect_output "the container control" "variable: AWS_SECRET_ACCESS_KEY=${CANARY}-value"
      expect_output "the container control" "SECRET=${CANARY}-file"
      return 0
    fi
    sleep 1
  done
  die "an ordinary container does not reach the listener at ${address}:${PORT}, so a refusal would prove nothing: ${RUN_OUTPUT}"
}

# Runs a command in the tree with a canary in variables a program under test
# may read, and without the one that turns run-sandboxed.sh off on a runner
# GitHub hosts.
with_canaries() {
  local tree="${1}" name
  shift
  local variables=()
  for name in STATERADAR_API_TOKEN STATERADAR_API_URL STATERADAR_PROJECT_ID AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    AWS_SESSION_TOKEN AWS_PROFILE AWS_CONFIG_FILE KUBECONFIG GITHUB_TOKEN GH_TOKEN SSH_AUTH_SOCK HTTPS_PROXY; do
    variables+=("${name}=${CANARY}-value")
  done
  cd "${tree}"
  env -u RUNNER_ENVIRONMENT "${variables[@]}" "$@"
}

# The control for the sandbox: the same command directly on this machine.
check_host_control() {
  local address="${1}" tree="${2}"
  run with_canaries "${tree}" bash probe.sh "${address}" "${PORT}"
  expect_output "the host control" "answer: reached"
  expect_output "the host control" "variable: STATERADAR_API_TOKEN=${CANARY}-value"
  expect_output "the host control" "SECRET=${CANARY}-file"
}

# check_isolated_run SCRIPT ADDRESS TREE: the probe through one of the two
# scripts.
check_isolated_run() {
  local name="${1}" address="${2}" tree="${3}" file uid
  uid="$(id -u)"
  run with_canaries "${tree}" "${SCRIPTS_DIR}/${name}" bash probe.sh "${address}" "${PORT}"
  if [[ "${RUN_STATUS}" -ne 0 ]]; then
    fail "${name}: exited ${RUN_STATUS}"
  fi
  expect_output "${name}" "/dev/tcp/${address}/${PORT}: Network is unreachable"
  expect_no_output "${name}" "answer: reached"
  # In every planted value and file; the message about a file left out names
  # it but holds no canary.
  expect_no_output "${name}" "${CANARY}"
  # Set by the image: Docker's own variables, which can hold the proxy
  # settings of its configuration, are dropped as well.
  expect_no_output "${name}" "GOLANG_VERSION="
  expect_output "${name}" $'\n'"variable: HOME=/tmp/home"$'\n'
  expect_output "${name}" $'\n'"uid: ${uid}"$'\n'
  for file in "${COPIED[@]}"; do
    expect_output "${name}" $'\n'"file: $(printf '%q' "./${file}")"$'\n'
  done
  for file in "${WITHHELD[@]}" deleted; do
    expect_no_output "${name}" $'\n'"file: $(printf '%q' "./${file}")"$'\n'
  done
}

# The command's own exit status is the script's: a failed test must fail.
check_exit_status() {
  local name="${1}" tree="${2}"
  run with_canaries "${tree}" "${SCRIPTS_DIR}/${name}" bash -c 'exit 7'
  if [[ "${RUN_STATUS}" -ne 7 ]]; then
    fail "a command that exits 7: ${name} exited ${RUN_STATUS}"
  fi
}

# run-sandboxed.sh runs nothing where it cannot make a sandbox, unless this is
# a runner GitHub hosts. Both variables must say so.
check_no_sandbox() {
  local tree="${1}" tool target bin="${WORK_DIR}/bin"
  mkdir "${bin}"
  for tool in bash env dirname git tar mktemp mkdir rm ls id; do
    target="$(command -v "${tool}")"
    ln -s "${target}" "${bin}/${tool}"
  done
  run with_canaries "${tree}" env PATH="${bin}" "${SCRIPTS_DIR}/run-sandboxed.sh" bash -c 'printf "the command ran\n"'
  if [[ "${RUN_STATUS}" -eq 0 ]]; then
    fail "without bwrap: run-sandboxed.sh exited 0"
  fi
  expect_output "without bwrap" "bwrap (bubblewrap) is required"
  expect_no_output "without bwrap" "the command ran"
  run with_canaries "${tree}" env PATH="${bin}" GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=self-hosted \
    "${SCRIPTS_DIR}/run-sandboxed.sh" bash -c 'printf "the command ran\n"'
  expect_output "without bwrap on a self-hosted runner" "bwrap (bubblewrap) is required"
  expect_no_output "without bwrap on a self-hosted runner" "the command ran"
  run with_canaries "${tree}" env PATH="${bin}" GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=github-hosted \
    "${SCRIPTS_DIR}/run-sandboxed.sh" bash -c 'printf "the command ran\n"'
  expect_output "on a runner GitHub hosts" "running without a sandbox"$'\n'"the command ran"
}

# A tracked directory replaced by a symlink: git still lists the file below
# it, which now lies outside the tree.
check_symlinked_directory() {
  local tree="${WORK_DIR}/linked" outside="${WORK_DIR}/elsewhere"
  mkdir -p "${tree}/dir" "${outside}" "${WORK_DIR}/exported"
  git init --quiet "${tree}"
  printf 'x\n' >"${tree}/dir/file"
  git -C "${tree}" add -- dir/file
  rm -r "${tree}/dir"
  printf '%s\n' "${CANARY}" >"${outside}/file"
  ln -s "${outside}" "${tree}/dir"
  cd "${tree}"
  run "${SCRIPTS_DIR}/export-tree.sh" "${WORK_DIR}/exported"
  if [[ "${RUN_STATUS}" -eq 0 ]]; then
    fail "a tracked directory that is a symlink: exported"
  fi
  expect_output "a tracked directory that is a symlink" "dir is a symlink"
}

# Runs isolated-entry.sh in a container like run-isolated.sh's but for the
# arguments, which come last so that they win.
enter() {
  docker run --rm --label "${LABEL}=${RUN_ID}" --user 65534:65534 \
    --tmpfs /tmp:rw,exec,nosuid,nodev,mode=1777 \
    --mount "type=bind,source=${SCRIPTS_DIR}/isolated-entry.sh,target=/entry.sh,readonly" \
    "$@" --entrypoint bash "${IMAGE}" /entry.sh printf 'the command ran\n'
}

# A container whose loopback interface got one more setting; the entry then
# joins its network.
start_changed_loopback() {
  local name="${1}"
  shift
  docker run --detach --name "${name}" --label "${LABEL}=${RUN_ID}" --network none --cap-add NET_ADMIN --user 0:0 \
    --entrypoint sh "${ROUTE_IMAGE}" -c '"$@" && exec sleep 300' _ "$@" >/dev/null
}

# isolated-entry.sh itself: the container as it should be passes, and each
# way of not being isolated is refused by the check meant for it.
check_entry() {
  local empty="${WORK_DIR}/empty" with_env="${WORK_DIR}/with-env" with_git="${WORK_DIR}/with-git" name
  mkdir -p "${empty}" "${with_env}/sub" "${with_git}/.git"
  printf 'x\n' >"${with_env}/sub/.env.local"
  chmod -R a+rX "${WORK_DIR}"
  local source=(--mount "type=bind,source=${empty},target=/src,readonly")
  local locked=(--read-only --cap-drop ALL --security-opt no-new-privileges)

  run enter --network none "${locked[@]}" "${source[@]}"
  if [[ "${RUN_STATUS}" -ne 0 || "${RUN_OUTPUT}" != "the command ran" ]]; then
    fail "the entry in an isolated container: exited ${RUN_STATUS}: ${RUN_OUTPUT}"
  fi

  run enter --network bridge "${locked[@]}" "${source[@]}"
  expect_refused "a container on a bridge network" "the network interfaces are"
  run enter --network host "${locked[@]}" "${source[@]}"
  expect_refused "a container on the host's network" "the network interfaces are"

  name="stateradar-isolated-route-${RUN_ID}"
  start_changed_loopback "${name}" ip route add 203.0.113.0/24 dev lo
  run enter --network "container:${name}" "${locked[@]}" "${source[@]}"
  expect_refused "a container with a route" "the route table is not empty"
  name="stateradar-isolated-address-${RUN_ID}"
  start_changed_loopback "${name}" ip address add 192.0.2.1/32 dev lo
  run enter --network "container:${name}" "${locked[@]}" "${source[@]}"
  expect_refused "a container that finds an outside address" "a connection to 192.0.2.1 did not fail as unreachable"

  run enter --network none "${locked[@]}" "${source[@]}" --mount "type=bind,source=${empty},target=/root/.aws,readonly"
  expect_refused "a container with one more mount" "the mount /root/.aws (ro) is not one it may have"
  run enter --network none "${locked[@]}" --mount "type=bind,source=${empty},target=/src"
  expect_refused "a container with a writable source" "the mount /src (rw) is not one it may have"
  run enter --network none --cap-drop ALL --security-opt no-new-privileges "${source[@]}"
  expect_refused "a container with a writable root" "the mount / (rw) is not one it may have"
  run enter --network none --read-only --security-opt no-new-privileges "${source[@]}"
  expect_refused "a container with capabilities" "it keeps capabilities"
  run enter --network none --read-only --cap-drop ALL "${source[@]}"
  expect_refused "a container that may gain privileges" "no_new_privs is not set"

  run enter --network none "${locked[@]}" --mount "type=bind,source=${with_env},target=/src,readonly"
  expect_refused "a source with an environment file" "/src holds files named like environment files: /src/sub/.env.local"
  run enter --network none "${locked[@]}" --mount "type=bind,source=${with_git},target=/src,readonly"
  expect_refused "a source with .git" "/src holds .git"
}

main() {
  [[ "$#" -eq 1 ]] || die "usage: scripts/check-isolation.sh IMAGE"
  ROUTE_IMAGE="${1}"
  local git_vars git_local_vars address tree script
  # Under a hook git exports GIT_DIR and friends; with them the throwaway
  # repositories below would be the caller's.
  git_vars="$(git rev-parse --local-env-vars)"
  mapfile -t git_local_vars <<<"${git_vars}"
  unset "${git_local_vars[@]}"
  SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

  trap cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap 'exit 129' HUP
  WORK_DIR="$(mktemp -d)"
  tree="${WORK_DIR}/tree"
  make_tree "${tree}"
  cd "${tree}"
  IMAGE="$("${SCRIPTS_DIR}/run-isolated.sh" --image)"
  start_listener
  address="$(docker inspect --format '{{.NetworkSettings.Networks.bridge.IPAddress}}' "${LISTENER}")"
  [[ -n "${address}" ]] || die "the listener has no address on the bridge network"

  check_container_control "${address}" "${tree}"
  check_host_control "${address}" "${tree}"
  for script in run-isolated.sh run-sandboxed.sh; do
    check_isolated_run "${script}" "${address}" "${tree}"
    check_exit_status "${script}" "${tree}"
  done
  check_no_sandbox "${tree}"
  check_symlinked_directory
  check_entry

  if [[ "${FAILURES}" -ne 0 ]]; then
    die "${FAILURES} check(s) failed"
  fi
  log "all ${CASES} cases passed: ${address}:${PORT} answers an ordinary container and this machine, and is unreachable from the isolated ones"
}

main "$@"
