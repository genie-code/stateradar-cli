#!/usr/bin/env bash
#
# Decides whether the tag a release workflow run was started for may be
# released, before anything is built: the tag must be a full release version
# (vMAJOR.MINOR.PATCH, optionally -alpha.N, -beta.N or -rc.N), and the commit
# it names must be the checked-out commit, the commit the run was started for,
# and on origin/main. A moving tag such as v1 is never a release.
#
# Usage: scripts/release-tag.sh   (in the release workflow, after a checkout
# with the whole history)
#
# Reads GITHUB_REF and GITHUB_SHA, which the runner sets, and never takes the
# tag from an expression pasted into a script. When GITHUB_OUTPUT is set, it
# writes tag, version (the tag without its v) and prerelease (true or false)
# there; otherwise it prints them.
#
# Requires: bash 4.4+ and git.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'release-tag: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
# [0-9] means the ASCII digits only in the C locale.
export LC_ALL=C

readonly TAG_PATTERN='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(alpha|beta|rc)\.[1-9][0-9]*)?$'
readonly MAIN_REF="refs/remotes/origin/main"

log() {
  printf 'release-tag: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# Prints the tag name of a ref that names a release version, and fails for
# any other ref.
release_tag() {
  local ref="${1}" tag
  [[ "${ref}" == refs/tags/* ]] || die "the run was not started by a tag (ref ${ref@Q})"
  tag="${ref#refs/tags/}"
  [[ "${tag}" =~ ${TAG_PATTERN} ]] || die "tag ${tag@Q} is not a release version such as v1.2.3 or v1.2.3-rc.1; nothing is released"
  printf '%s\n' "${tag}"
}

commit_of() {
  git rev-parse --verify --quiet --end-of-options "${1}^{commit}" || die "${2} does not name a commit"
}

check_on_main() {
  local commit="${1}" status=0 shallow
  shallow="$(git rev-parse --is-shallow-repository)"
  [[ "${shallow}" == "false" ]] || die "the checkout is shallow, so whether the tag is on main cannot be told; check out the whole history"
  git rev-parse --verify --quiet "${MAIN_REF}^{commit}" >/dev/null || die "${MAIN_REF} was not fetched"
  git merge-base --is-ancestor "${commit}" "${MAIN_REF}" || status=$?
  case "${status}" in
    0) ;;
    1) die "commit ${commit} is not on origin/main; release tags go only on commits of main, so nothing is released" ;;
    *) die "git merge-base failed with status ${status}" ;;
  esac
}

write_outputs() {
  local tag="${1}" prerelease="false" outputs
  if [[ "${tag}" == *-* ]]; then
    prerelease="true"
  fi
  outputs="$(printf 'tag=%s\nversion=%s\nprerelease=%s\n' "${tag}" "${tag#v}" "${prerelease}")"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s\n' "${outputs}" >>"${GITHUB_OUTPUT}"
  else
    printf '%s\n' "${outputs}"
  fi
}

main() {
  local ref="${GITHUB_REF:?GITHUB_REF must be set}"
  local run_commit="${GITHUB_SHA:?GITHUB_SHA must be set}"
  local tag tag_commit head_commit

  tag="$(release_tag "${ref}")"
  tag_commit="$(commit_of "refs/tags/${tag}" "tag ${tag}")"
  head_commit="$(commit_of HEAD "HEAD")"
  [[ "${tag_commit}" == "${run_commit}" ]] || die "tag ${tag} names ${tag_commit}, but the run was started for ${run_commit}; the tag moved, nothing is released"
  [[ "${head_commit}" == "${tag_commit}" ]] || die "the checkout is at ${head_commit}, not at the tag's commit ${tag_commit}"
  check_on_main "${tag_commit}"

  log "releasing ${tag} from ${tag_commit}, which is on origin/main"
  write_outputs "${tag}"
}

main "$@"
