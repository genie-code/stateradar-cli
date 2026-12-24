#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Proves that scripts/run-isolated.sh and scripts/run-sandboxed.sh isolate
# what they run, and that their checks (scripts/isolated-entry.sh) refuse a
# container that is not isolated. make ci-local runs it first.
#
# A probe tries to open a connection to a literal address, prints its
# environment and the first process's, and prints its files. In a container on
# this machine's network, given the throwaway tree and variables made here, it
# reaches a listener on that address and prints the planted files and values;
# that is the control without which a refusal would prove nothing. Through the
# two scripts, with the same address, tree and variables, it must be refused by
# the kernel and print none of them. A second control shows that this machine
# reaches the listener; it only connects and reads the answer. No name is
# resolved and no other host is involved: the listener is a container on this
# machine.
#
# The check must not disturb this machine's network, which other work uses at
# the same time. So no container it starts is on a bridge network, for which
# Docker adds an interface to the machine and removes it again.
#
# It also shows, with a stand-in for go, that the isolation mode of the
# Makefile (STATERADAR_REQUIRE_ISOLATION) refuses make test before it starts
# go, and that the CLI runs against a fake API in an isolated run
# (scripts/with-fake-api.sh), which starts nothing on this machine.
#
# No message repeats what a probe printed. Before it starts a container, this
# script runs itself against stand-ins that make its checks fail to show that.
# The stand-in for docker also shows that every container this script and
# run-isolated.sh start is given --network none, host or container:NAME.
#
# This script drops every variable of the caller but those listed in
# clear_environment before it starts anything.
#
# Usage: scripts/check-isolation.sh [--without-report-check] IMAGE
#   --without-report-check  leave out that first step, which passes this
#   IMAGE  an image with sh, ip and sleep (the Makefile passes its pinned
#          YQ_IMAGE), to change a network the entry must then refuse
#
# Requires: bash 4.4+, git, make, awk, docker (daemon running on this
# machine's network, as on Linux), and what the two scripts require.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'check-isolation: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit

readonly LABEL="stateradar-isolated"
readonly RUN_ID="check-$$-${RANDOM}"
readonly LISTENER="stateradar-isolated-listener-${RUN_ID}"
readonly LISTENER_LIFETIME_SECONDS=600
# How long a container started here may take to be ready.
readonly START_TIMEOUT_SECONDS=20
# In every value and every file the probe must not see.
readonly CANARY="isolation-canary"
# A value that is no canary and must not be in any message.
readonly BYSTANDER="isolation-bystander"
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
RUN_EXPLAINED=""
# What enter mounts at /tmp.
TMP_MOUNT=()

log() {
  printf 'check-isolation: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# Says what the last command's output may show: the lines the isolation
# scripts wrote themselves, which name files, mounts and interfaces and hold
# no variable and no file content. The probe marks every line it prints, so
# none of its lines is taken for one of theirs.
explain() {
  local line
  if [[ -n "${RUN_EXPLAINED}" ]]; then
    return 0
  fi
  RUN_EXPLAINED=1
  while IFS= read -r line; do
    case "${line}" in
      "run-isolated: "* | "run-sandboxed: "* | "export-tree: "* | "isolated-entry: "*) log "  ${line}" ;;
      *) ;;
    esac
  done <<<"${RUN_OUTPUT}"
}

fail() {
  log "FAIL $* (exit status ${RUN_STATUS}; the output is not shown, since it can hold variables)"
  explain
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

# Drops what the caller exported, so that nothing started here can print it.
# What stays finds the programs, Docker and the Go toolchain.
clear_environment() {
  local name names
  names="$(compgen -e)"
  while IFS= read -r name; do
    case "${name}" in
      PATH | HOME | TMPDIR | XDG_CONFIG_HOME | XDG_RUNTIME_DIR) ;;
      DOCKER_HOST | DOCKER_CONTEXT | DOCKER_CONFIG | DOCKER_TLS_VERIFY | DOCKER_CERT_PATH) ;;
      GOPATH | GOMODCACHE | GOENV | GOTOOLCHAIN) ;;
      *) unset "${name}" ;;
    esac
  done <<<"${names}"
}

# Runs a command, keeping its exit status and its output.
run() {
  CASES=$((CASES + 1))
  RUN_STATUS=0
  RUN_EXPLAINED=""
  RUN_OUTPUT="$("$@" 2>&1)" || RUN_STATUS=$?
}

expect_output() {
  if [[ "${RUN_OUTPUT}" != *"${2}"* ]]; then
    fail "$(printf '%s: the output lacks %q' "${1}" "${2}")"
  fi
}

expect_no_output() {
  if [[ "${RUN_OUTPUT}" == *"${2}"* ]]; then
    fail "$(printf '%s: the output holds %q' "${1}" "${2}")"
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
  # One stream, so that no line is split by one of another, and one mark on
  # every line.
  cat >"${tree}/probe.sh" <<'PROBE'
{
  if exec 3<>"/dev/tcp/${1}/${2}"; then
    read -r -t 5 answer <&3
    printf 'answer: %s\n' "${answer}"
  fi
  env
  tr '\0' '\n' </proc/1/environ
  printf 'uid: %s\n' "$(id -u)"
  find . -name .git -prune -o ! -type d -print0 | while IFS= read -r -d '' file; do
    printf 'file: %q\n' "${file}"
    cat -- "${file}"
  done
} 2>&1 | sed 's/^/probe: /'
PROBE
  git -C "${tree}" add --force -- .env deleted probe.sh go.mod
  rm "${tree}/deleted"
}

# Where the listener is: the address this machine has on Docker's default
# bridge network. A container on this machine's network reaches it like any
# other address of the machine, no container has to join the bridge for that,
# and an isolated one has no route to it.
listener_address() {
  local listed line
  listed="$(docker network inspect --format '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' bridge)" \
    || die "Docker has no default bridge network, whose gateway address the listener needs"
  while IFS= read -r line; do
    if [[ "${line}" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
      printf '%s\n' "${line}"
      return 0
    fi
  done <<<"${listed}"
  die "Docker's default bridge network has no IPv4 gateway address, which the listener needs"
}

# Starts the listener on this machine's network and prints its port. It is
# bound to the one address, never to all of them. The kernel picks a free port
# and the listener answers with its own name, so two checks at a time neither
# collide nor take each other's listener for their own. It ends by itself in
# case nothing is left to remove it.
start_listener() {
  local address="${1}" attempt said
  # shellcheck disable=SC2016 # reason: the variables are perl's
  docker run --detach --name "${LISTENER}" --label "${LABEL}=${RUN_ID}" --network host \
    --read-only --cap-drop ALL --security-opt no-new-privileges --user 65534:65534 \
    --entrypoint perl "${IMAGE}" -MIO::Socket::INET -e '
      my ($address, $name, $lifetime) = @ARGV;
      $SIG{ALRM} = sub { exit };
      alarm $lifetime;
      $| = 1;
      my $listener = IO::Socket::INET->new(LocalAddr => $address, Listen => 5) or die "cannot listen on $address: $!\n";
      print $listener->sockhost . ":" . $listener->sockport . "\n";
      while (my $client = $listener->accept) { print $client "$name\n"; close $client }
    ' "${address}" "${LISTENER}" "${LISTENER_LIFETIME_SECONDS}" >/dev/null
  for ((attempt = 0; attempt < START_TIMEOUT_SECONDS * 5; attempt++)); do
    said="$(docker logs "${LISTENER}" 2>&1)" || die "the listener's port cannot be read: ${said}"
    if [[ "${said}" == "${address}":+([0-9]) ]]; then
      printf '%s\n' "${said##*:}"
      return 0
    fi
    [[ -z "${said}" ]] || die "the listener did not start on ${address}: ${said}"
    sleep 0.2
  done
  die "the listener did not name its port within ${START_TIMEOUT_SECONDS} seconds"
}

# The control for the container: one on this machine's network, with the tree
# itself mounted and a canary passed on, reaches the listener and shows what
# must not leak.
check_container_control() {
  local address="${1}" port="${2}" tree="${3}" uid gid
  uid="$(id -u)"
  gid="$(id -g)"
  run docker run --rm --label "${LABEL}=${RUN_ID}" --network host \
    --cap-drop ALL --security-opt no-new-privileges --user "${uid}:${gid}" \
    --env "AWS_SECRET_ACCESS_KEY=${CANARY}-value" \
    --mount "type=bind,source=${tree},target=/src,readonly" --workdir /src --entrypoint bash "${IMAGE}" probe.sh "${address}" "${port}"
  if [[ "${RUN_OUTPUT}" != *"probe: answer: ${LISTENER}"$'\n'* ]]; then
    die "a container on this machine's network does not reach this run's listener at ${address}:${port}, so a refusal would prove nothing (exit status ${RUN_STATUS})"
  fi
  expect_output "the container control" "probe: AWS_SECRET_ACCESS_KEY=${CANARY}-value"
  expect_output "the container control" "probe: GOLANG_VERSION="
  expect_output "the container control" "probe: SECRET=${CANARY}-file"
}

# Runs a command in the tree with a canary in variables a program under test
# may read.
with_canaries() {
  local tree="${1}" name
  shift
  local variables=()
  for name in STATERADAR_API_TOKEN STATERADAR_API_URL STATERADAR_PROJECT_ID AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    AWS_SESSION_TOKEN AWS_PROFILE AWS_CONFIG_FILE KUBECONFIG GITHUB_TOKEN GH_TOKEN SSH_AUTH_SOCK HTTPS_PROXY; do
    variables+=("${name}=${CANARY}-value")
  done
  # Not canaries: they would make the scripts copy other files.
  variables+=(TAR_OPTIONS=--dereference GIT_DIR=/nonexistent GIT_INDEX_FILE=/nonexistent)
  cd "${tree}"
  env "${variables[@]}" "$@"
}

# The control for the sandbox: this machine reaches the listener. It reads
# nothing but the answer, because here there is a real environment and real
# files to read.
check_host_control() {
  local address="${1}" port="${2}"
  # shellcheck disable=SC2016 # reason: the variables belong to the inner bash
  run timeout 10 bash -c 'exec 3<>"/dev/tcp/${1}/${2}" && read -r -t 5 answer <&3 && printf "answer: %s\n" "${answer}"' _ "${address}" "${port}"
  if [[ "${RUN_STATUS}" -ne 0 || "${RUN_OUTPUT}" != "answer: ${LISTENER}" ]]; then
    fail "the host control: this machine does not reach this run's listener, or the control printed more than its answer"
  fi
}

# check_isolated_run SCRIPT ADDRESS PORT TREE: the probe through one of the two
# scripts.
check_isolated_run() {
  local name="${1}" address="${2}" port="${3}" tree="${4}" file uid
  uid="$(id -u)"
  run with_canaries "${tree}" "${SCRIPTS_DIR}/${name}" bash probe.sh "${address}" "${port}"
  if [[ "${RUN_STATUS}" -ne 0 ]]; then
    fail "${name}: the probe did not end well"
  fi
  expect_output "${name}" "/dev/tcp/${address}/${port}: Network is unreachable"
  expect_no_output "${name}" "probe: answer: "
  # In every planted value and file; the message about a file left out names
  # it but holds no canary.
  expect_no_output "${name}" "${CANARY}"
  # Set by the image: Docker's own variables, which can hold the proxy
  # settings of its configuration, are dropped as well.
  expect_no_output "${name}" "probe: GOLANG_VERSION="
  expect_output "${name}" $'\nprobe: HOME=/tmp/home\n'
  expect_output "${name}" $'\n'"probe: uid: ${uid}"$'\n'
  for file in "${COPIED[@]}"; do
    expect_output "${name}" $'\n'"probe: file: $(printf '%q' "./${file}")"$'\n'
  done
  for file in "${WITHHELD[@]}" deleted; do
    expect_no_output "${name}" $'\n'"probe: file: $(printf '%q' "./${file}")"$'\n'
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
  for tool in bash env dirname git tar mktemp mkdir rm ls; do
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
  run with_canaries "${tree}" env PATH="${bin}" RUNNER_ENVIRONMENT=github-hosted \
    "${SCRIPTS_DIR}/run-sandboxed.sh" bash -c 'printf "the command ran\n"'
  expect_output "without bwrap and without GITHUB_ACTIONS" "bwrap (bubblewrap) is required"
  expect_no_output "without bwrap and without GITHUB_ACTIONS" "the command ran"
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

# Runs a command from the root of this checkout with nothing in its
# environment but a PATH that holds a stand-in for go and no other go, and the
# given variables.
#
# in_checkout [NAME=VALUE...] COMMAND [ARGUMENT...]
in_checkout() {
  rm -f "${WORK_DIR}/go-started"
  cd "${SCRIPTS_DIR}/.."
  env -i PATH="${WORK_DIR}/checkout-bin" "$@"
}

expect_go_not_started() {
  if [[ "${RUN_STATUS}" -eq 0 ]]; then
    fail "${1}: it exited 0"
  fi
  if [[ -e "${WORK_DIR}/go-started" ]]; then
    fail "${1}: it started go"
  fi
}

# expect_go_started NAME ARGUMENTS: go was started once, with ARGUMENTS.
expect_go_started() {
  local started=""
  if [[ -e "${WORK_DIR}/go-started" ]]; then
    started="$(<"${WORK_DIR}/go-started")"
  fi
  if [[ "${RUN_STATUS}" -ne 0 || "${started}" != "${2}" ]]; then
    fail "${1}: it did not run go ${2}"
  fi
}

# The isolation mode of this checkout's Makefile: while the variable is set,
# a target that runs the code on this machine starts no go. Unset, empty or 0,
# it starts the go command it always did.
check_mode() {
  local bin="${WORK_DIR}/checkout-bin" mode="STATERADAR_REQUIRE_ISOLATION" tool found target value
  local -A commands=([test]="test -race -count=1 ./...")
  mkdir "${bin}"
  for tool in awk bash git make; do
    found="$(command -v "${tool}")"
    ln -s "${found}" "${bin}/${tool}"
  done
  cat >"${bin}/go" <<'STAND_IN'
#!/bin/sh
echo "$*" >>"${0%/*}/../go-started"
STAND_IN
  chmod +x "${bin}/go"
  for target in "${!commands[@]}"; do
    for value in 1 true; do
      run in_checkout "${mode}=${value}" make "${target}"
      expect_go_not_started "make ${target} with ${mode}=${value}"
      expect_output "make ${target} with ${mode}=${value}" "use make test-isolated"
    done
    for value in "" 0; do
      run in_checkout "${mode}=${value}" make "${target}"
      expect_go_started "make ${target} with ${mode}=${value}" "${commands[${target}]}"
    done
    run in_checkout make "${target}"
    expect_go_started "make ${target} without ${mode}" "${commands[${target}]}"
  done
  run in_checkout scripts/with-fake-api.sh true
  expect_go_not_started "with-fake-api.sh on this machine"
  expect_output "with-fake-api.sh on this machine" "this is no isolated run"
}

# The CLI of this checkout through with-fake-api.sh: its scan reaches the fake
# API and reports the drift found there, and its exit status is the script's.
check_cli() {
  local name="with-fake-api.sh"
  cd "${SCRIPTS_DIR}/.."
  run "${SCRIPTS_DIR}/run-isolated.sh" scripts/with-fake-api.sh stateradar scan --wait --fail-on-drift /tmp/state.tfstate
  if [[ "${RUN_STATUS}" -ne 2 ]]; then
    fail "${name}: a scan that finds drift exited ${RUN_STATUS}, expected 2"
  fi
  expect_output "${name}" "aws_s3_bucket fake "
}

# Runs isolated-entry.sh in a container like run-isolated.sh's but for the
# arguments, which come last so that they win.
enter() {
  docker run --rm --label "${LABEL}=${RUN_ID}" --user 65534:65534 \
    "${TMP_MOUNT[@]}" \
    --mount "type=bind,source=${WORK_DIR}/entry.sh,target=/entry.sh,readonly" \
    "$@" --entrypoint bash "${IMAGE}" /entry.sh printf 'the command ran\n'
}

# A container with no network of Docker's in whose own network one thing was
# changed; the entry then joins it. docker run --detach returns before the
# change is made.
start_changed_network() {
  local name="${1}" attempt
  shift
  docker run --detach --name "${name}" --label "${LABEL}=${RUN_ID}" --network none --cap-add NET_ADMIN --user 0:0 \
    --entrypoint sh "${ROUTE_IMAGE}" -c '"$@" && touch /changed && exec sleep 300' _ "$@" >/dev/null
  for ((attempt = 0; attempt < START_TIMEOUT_SECONDS * 5; attempt++)); do
    if docker exec "${name}" test -e /changed 2>/dev/null; then
      return 0
    fi
    sleep 0.2
  done
  die "the container ${name} did not run: $*"
}

# isolated-entry.sh itself: the container as it should be passes, and each
# way of not being isolated is refused by the check meant for it.
check_entry() {
  local empty="${WORK_DIR}/empty" with_env="${WORK_DIR}/with-env" with_git="${WORK_DIR}/with-git" with_tmp="${WORK_DIR}/with-tmp" name
  # A name for each pattern, in a directory of its own so that no name is
  # part of another in the message.
  local env_files=(a/.env b/.env.local c/prod.env d/app.env.json e/.envrc f/.envrc.local g/PROD.ENV h/.ENVRC)
  mkdir -p "${empty}" "${with_git}/.git" "${with_tmp}"
  for name in "${env_files[@]}"; do
    mkdir -p "${with_env}/${name%/*}"
    printf 'x\n' >"${with_env}/${name}"
  done
  printf 'x\n' >"${with_tmp}/file"
  cp "${SCRIPTS_DIR}/isolated-entry.sh" "${WORK_DIR}/entry.sh"
  # The entry runs as another user here, whatever the caller's umask.
  chmod -R a+rX "${WORK_DIR}"
  local source=(--mount "type=bind,source=${empty},target=/src,readonly")
  local locked=(--read-only --cap-drop ALL --security-opt no-new-privileges)

  TMP_MOUNT=(--tmpfs "/tmp:rw,exec,nosuid,nodev,mode=1777")
  run enter --network none "${locked[@]}" "${source[@]}"
  if [[ "${RUN_STATUS}" -ne 0 || "${RUN_OUTPUT}" != "the command ran" ]]; then
    fail "the entry in an isolated container: it did not run the command, or printed more"
  fi

  run enter --network host "${locked[@]}" "${source[@]}"
  expect_refused "a container on the host's network" "the network interfaces are"

  # The pair of interfaces a bridge network needs, both ends of it in this
  # container. Not a dummy interface: loading its kernel module can add one to
  # this machine.
  name="stateradar-isolated-interface-${RUN_ID}"
  start_changed_network "${name}" ip link add eth0 type veth
  run enter --network "container:${name}" "${locked[@]}" "${source[@]}"
  expect_refused "a container with one more interface" "the network interfaces are"
  name="stateradar-isolated-route-${RUN_ID}"
  start_changed_network "${name}" ip route add 203.0.113.0/24 dev lo
  run enter --network "container:${name}" "${locked[@]}" "${source[@]}"
  expect_refused "a container with a route" "the route table is not empty"
  name="stateradar-isolated-address-${RUN_ID}"
  start_changed_network "${name}" ip address add 192.0.2.1/32 dev lo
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
  expect_refused "a source with an environment file" "/src holds files named like environment files: /src/"
  for name in "${env_files[@]}"; do
    expect_output "a source with the environment file ${name}" "/src/${name}"
  done
  run enter --network none "${locked[@]}" --mount "type=bind,source=${with_git},target=/src,readonly"
  expect_refused "a source with .git" "/src holds .git"

  run enter --network none --pid host "${locked[@]}" "${source[@]}"
  expect_refused "a container with the host's process ids" "it shares a PID namespace"
  TMP_MOUNT=(--mount "type=bind,source=${with_tmp},target=/tmp")
  run enter --network none "${locked[@]}" "${source[@]}"
  expect_refused "a container with a directory of the host at /tmp" "/tmp is not empty"
}

# This script again, with stand-ins for docker and bwrap that make its checks
# fail and print a value no message may repeat, once with the answer of its own
# listener and once with another run's. The same value is in a variable of the
# caller, which must not reach what the script starts. The stand-in for docker
# also notes every command that could add an interface to this machine, and any
# it does not know.
check_reports() {
  local bin="${WORK_DIR}/stand-ins" answer answered name commands
  mkdir "${bin}"
  cat >"${bin}/docker" <<'STAND_IN'
#!/usr/bin/env bash
if [[ -v ISOLATION_BYSTANDER ]]; then
  : >"${0%/*}/inherited"
fi
case "${0##*/} $*" in
  "bwrap "*) cat -- "${0%/*}/output" ;;
  "docker network inspect "*) printf '255.255.255.255\n' ;;
  "docker inspect "*) printf 'running healthy\n' ;;
  "docker logs "*)
    output="$(<"${0%/*}/output")"
    printf '%s\n' "${output//THIS-LISTENER/${!#}}" >"${0%/*}/output"
    printf '255.255.255.255:40000\n'
    ;;
  "docker exec "* | "docker ps "* | "docker rm "*) ;;
  "docker run "*" --network none "* | "docker run "*" --network host "* | "docker run "*" --network container:"*)
    [[ "${2}" == "--detach" ]] || cat -- "${0%/*}/output"
    ;;
  *) printf 'docker %s\n' "${*//$'\n'/ }" >>"${0%/*}/unexpected" ;;
esac
STAND_IN
  cp "${bin}/docker" "${bin}/bwrap"
  printf '#!/bin/sh\n' >"${bin}/sleep"
  printf '#!/bin/sh\necho %s\n' "${BYSTANDER}" >"${bin}/make"
  chmod +x "${bin}"/*
  cd "${WORK_DIR}"
  for answer in own another; do
    name="this script's report of failures (answer: ${answer})"
    answered="stateradar-isolated-listener-check-0-0"
    [[ "${answer}" == "another" ]] || answered="THIS-LISTENER"
    printf 'probe: answer: %s\nprobe: ISOLATION_BYSTANDER=%s\n%s\n' "${answered}" "${BYSTANDER}" "${BYSTANDER}" >"${bin}/output"
    run env PATH="${bin}:${PATH}" ISOLATION_BYSTANDER="${BYSTANDER}" "${SCRIPTS_DIR}/check-isolation.sh" --without-report-check "${ROUTE_IMAGE}"
    if [[ "${RUN_STATUS}" -eq 0 ]]; then
      fail "${name}: it passed"
    fi
    if [[ "${answer}" == "own" ]]; then
      expect_output "${name}" "check-isolation: FAIL the container control: "
      expect_output "${name}" "check-isolation: FAIL the host control: "
      expect_output "${name}" "check-isolation: FAIL run-isolated.sh: "
      expect_output "${name}" "check-isolation: FAIL run-sandboxed.sh: "
      expect_output "${name}" "check-isolation: FAIL the entry in an isolated container: "
      expect_output "${name}" "check-isolation: FAIL with-fake-api.sh: "
    else
      expect_output "${name}" "so a refusal would prove nothing"
    fi
    expect_output "${name}" "check-isolation: FAIL make test "
    expect_no_output "${name}" "${BYSTANDER}"
  done
  if [[ -e "${bin}/unexpected" ]]; then
    commands="$(<"${bin}/unexpected")"
    fail "docker commands the stand-in does not know, or a container without --network none, host or container:NAME: ${commands//$'\n'/; }"
  fi
  if [[ -e "${bin}/inherited" ]]; then
    fail "a variable of the caller reached what this script starts"
  fi
}

main() {
  local with_report_check=1 address port tree script
  if [[ "${1:-}" == "--without-report-check" ]]; then
    with_report_check=""
    shift
  fi
  [[ "$#" -eq 1 ]] || die "usage: scripts/check-isolation.sh [--without-report-check] IMAGE"
  ROUTE_IMAGE="${1}"
  clear_environment
  SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

  trap cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap 'exit 129' HUP
  WORK_DIR="$(mktemp -d)"
  if [[ -n "${with_report_check}" ]]; then
    check_reports
    [[ "${FAILURES}" -eq 0 ]] || die "${FAILURES} check(s) against the stand-ins failed; no container was started"
  fi
  check_mode
  tree="${WORK_DIR}/tree"
  make_tree "${tree}"
  cd "${tree}"
  IMAGE="$("${SCRIPTS_DIR}/run-isolated.sh" --image)"
  address="$(listener_address)"
  port="$(start_listener "${address}")"

  check_container_control "${address}" "${port}" "${tree}"
  check_host_control "${address}" "${port}"
  for script in run-isolated.sh run-sandboxed.sh; do
    check_isolated_run "${script}" "${address}" "${port}" "${tree}"
    check_exit_status "${script}" "${tree}"
  done
  check_no_sandbox "${tree}"
  check_symlinked_directory
  check_entry
  check_cli

  if [[ "${FAILURES}" -ne 0 ]]; then
    die "${FAILURES} check(s) failed"
  fi
  log "all ${CASES} cases passed: ${address}:${port} answers a container on this machine's network and this machine itself, and is unreachable from the isolated ones, and make test is refused in isolation mode"
}

main "$@"
