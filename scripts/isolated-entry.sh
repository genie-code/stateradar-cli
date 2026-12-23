#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# The first process inside the container of scripts/run-isolated.sh and the
# sandbox of scripts/run-sandboxed.sh: checks from the inside what is listed
# here, then replaces itself with the command, in an environment that holds
# only the variables listed below. An answer other than the expected one ends
# the run before the command.
#
# Checked: the network interfaces and IPv4 routes, that a connection to an
# outside address is unreachable, the mounts, that there are no capabilities
# and no_new_privs is set, that the PID namespace is its own, that /tmp is
# empty, and that /src is no working tree and holds no file named like an
# environment file. Not checked: the user, seccomp, the other namespaces, and
# mounts at or below /dev, /proc and /sys.
#
# Usage (inside): isolated-entry.sh COMMAND [ARGUMENT...]
#
# Requires: bash 4.4+, find, grep, timeout.
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

# An address of TEST-NET-1 (RFC 5737), which no host has.
readonly OUTSIDE_ADDRESS="192.0.2.1"

die() {
  printf 'isolated-entry: not isolated: %s\n' "$*" >&2
  exit 1
}

check_interfaces() {
  local lines line names=()
  mapfile -t lines </proc/net/dev
  # Two header lines, then one "name: counters" line for each interface.
  for line in "${lines[@]:2}"; do
    line="${line%%:*}"
    names+=("${line// /}")
  done
  [[ "${names[*]}" == "lo" ]] || die "the network interfaces are '${names[*]}', expected lo alone"
}

check_routes() {
  local lines
  mapfile -t lines </proc/net/route
  if [[ "${#lines[@]}" -ne 1 || "${lines[0]}" != Iface* ]]; then
    die "the route table is not empty: ${lines[*]}"
  fi
}

# What the two checks above promise, asked of the kernel.
check_unreachable() {
  local answer status=0
  # shellcheck disable=SC2016 # reason: the positional parameter belongs to the inner bash
  answer="$(timeout 5 bash -c 'exec 3<>"/dev/tcp/${1}/80"' _ "${OUTSIDE_ADDRESS}" 2>&1)" || status=$?
  if [[ "${status}" -eq 0 || "${answer}" != *"Network is unreachable"* ]]; then
    die "a connection to ${OUTSIDE_ADDRESS} did not fail as unreachable (status ${status}): ${answer}"
  fi
}

# Every mount must be one of these, and none but /tmp writable, apart from
# those at or below /dev, /proc and /sys and Docker's three files in /etc. The
# container has the first three and /tmp; the sandbox also gets the build
# output in dist/, this host's programs and libraries (/usr and, where they
# are no links into it, /bin and friends) and two files of /etc they need.
check_mounts() {
  local target options
  while read -r _ _ _ _ target options _; do
    case "${target} ${options%%,*}" in
      "/ ro" | "/entry.sh ro" | "/src ro" | "/tmp rw") ;;
      "/src/dist ro" | "/usr ro" | "/bin ro" | "/sbin ro" | "/lib ro" | "/lib64 ro") ;;
      "/etc/ld.so.cache ro" | "/etc/alternatives ro") ;;
      "/proc "* | "/proc/"* | "/dev "* | "/dev/"* | "/sys "* | "/sys/"*) ;;
      "/etc/hosts "* | "/etc/hostname "* | "/etc/resolv.conf "*) ;;
      *) die "the mount ${target} (${options%%,*}) is not one it may have" ;;
    esac
  done </proc/self/mountinfo
}

check_privileges() {
  grep -qE '^CapBnd:[[:space:]]+0+$' /proc/self/status || die "it keeps capabilities"
  grep -qE '^NoNewPrivs:[[:space:]]+1$' /proc/self/status || die "no_new_privs is not set"
}

# The entry is the first process of a container's own PID namespace, and the
# second of the sandbox's, after bwrap. Any other id means a shared one.
check_processes() {
  local first
  first="$(</proc/1/comm)"
  if [[ "$$" -ne 1 && ("$$" -ne 2 || "${first}" != "bwrap") ]]; then
    die "it shares a PID namespace: its first process has the id $$"
  fi
}

# The run's own /tmp is new. One with files in it is somebody else's.
check_tmp() {
  local present
  present="$(ls -A /tmp)"
  [[ -z "${present}" ]] || die "/tmp is not empty"
}

# The source must be the copy scripts/export-tree.sh makes, not a working
# tree.
check_source() {
  local found
  [[ ! -e /src/.git ]] || die "/src holds .git, so it is a working tree and not a copy"
  found="$(find /src \( -iname '*.env' -o -iname '*.env.*' -o -iname '.envrc' -o -iname '.envrc.*' \) -print)"
  [[ -z "${found}" ]] || die "/src holds files named like environment files: ${found//$'\n'/, }"
}

main() {
  [[ "$#" -gt 0 ]] || die "no command given"
  check_interfaces
  check_routes
  check_unreachable
  check_mounts
  check_privileges
  check_processes
  check_tmp
  check_source

  # The first directory exists in the container only, the last on systems
  # that keep shasum there.
  local clean_env=(
    "PATH=/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/bin/core_perl"
    "HOME=/tmp/home"
    "TMPDIR=/tmp"
    "GOPATH=/tmp/gopath"
    "GOCACHE=/tmp/go-build"
    "GOENV=off"
    "GOPROXY=off"
    "GOTOOLCHAIN=local"
    "GOWORK=off"
  )
  mkdir -p /tmp/home
  cd /src
  exec env -i "${clean_env[@]}" "$@"
}

main "$@"
