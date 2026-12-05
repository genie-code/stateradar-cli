#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Publishes the release of a tag with the files the release workflow built,
# checked and attested: it confirms through the GitHub API that the tag still
# names the commit the run built, creates the release as a draft with every
# file attached, compares the digests GitHub stored with the files, and only
# then publishes it, so the release is not public before its files are in
# place. A pre-release version (one with a -alpha.N, -beta.N or -rc.N suffix)
# is published as a pre-release and not marked latest; that is decided from
# the validated tag itself, so no second input can mark a pre-release as the
# latest full release.
#
# Usage: scripts/publish-release.sh DIR   (in the release workflow's publish
# job, after the files in DIR were checked and attested)
#
# Reads RELEASE_TAG, which the build job's scripts/release-tag.sh accepted,
# GITHUB_REPOSITORY and GITHUB_SHA, which the runner sets, and GH_TOKEN for
# gh.
#
# Requires: bash 4.4+, gh, sha256sum and sort.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'publish-release: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit nullglob
export LC_ALL=C

readonly TAG_PATTERN='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(alpha|beta|rc)\.[1-9][0-9]*)?$'
# An annotated tag can point at another tag; a commit reached through more
# tag objects than this is refused rather than followed.
readonly MAX_TAG_DEPTH=4

log() {
  printf 'publish-release: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# Prints the commit the tag names now, as the GitHub API reports it, peeling
# annotated tags.
remote_tag_commit() {
  local repo="${1}" tag="${2}" depth object type sha
  object="$(gh api "repos/${repo}/git/ref/tags/${tag}" --jq '.object.type + " " + .object.sha')" || die "could not read tag ${tag} from the GitHub API"
  for ((depth = 0; depth <= MAX_TAG_DEPTH; depth++)); do
    type="${object%% *}"
    sha="${object#* }"
    case "${type}" in
      commit)
        printf '%s\n' "${sha}"
        return 0
        ;;
      tag)
        object="$(gh api "repos/${repo}/git/tags/${sha}" --jq '.object.type + " " + .object.sha')" || die "could not read tag object ${sha} from the GitHub API"
        ;;
      *) die "tag ${tag} points at a ${type}, not a commit" ;;
    esac
  done
  die "tag ${tag} is nested more than ${MAX_TAG_DEPTH} levels deep"
}

# Fails when the tag has a release already, a draft an earlier run left
# included, so this run does not publish a release an earlier run created.
check_no_release() {
  local repo="${1}" tag="${2}" answer
  if answer="$(gh release view "${tag}" --repo "${repo}" --json isDraft --jq .isDraft 2>&1)"; then
    die "release ${tag} exists already (draft: ${answer}); delete a draft an earlier run left before running again"
  fi
  [[ "${answer}" == *"release not found"* ]] || die "could not tell whether release ${tag} exists: ${answer}"
}

# Prints "name sha256:digest" for each file, sorted.
local_digests() {
  local file sum
  for file in "$@"; do
    sum="$(sha256sum "${file}")"
    printf '%s sha256:%s\n' "${file##*/}" "${sum%% *}"
  done | sort
}

# Prints "name digest" for each asset of the tag's release, draft included,
# as GitHub stored it, sorted.
release_digests() {
  local repo="${1}" tag="${2}" listing
  listing="$(gh release view "${tag}" --repo "${repo}" --json assets --jq '.assets[] | .name + " " + .digest')" || die "could not read the assets of release ${tag}"
  sort <<<"${listing}"
}

main() {
  [[ "$#" -eq 1 ]] || die "usage: scripts/publish-release.sh DIR"
  local dir="${1}"
  local tag="${RELEASE_TAG:?RELEASE_TAG must be set}"
  local repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"
  local built_commit="${GITHUB_SHA:?GITHUB_SHA must be set}"
  local tag_commit notes want got
  local -a files flags

  [[ "${tag}" =~ ${TAG_PATTERN} ]] || die "RELEASE_TAG ${tag@Q} is not a release version"
  # The pattern allows a hyphen only before a pre-release suffix.
  flags=()
  if [[ "${tag}" == *-* ]]; then
    flags=(--prerelease --latest=false)
  fi
  files=("${dir}"/stateradar_*)
  [[ "${#files[@]}" -eq 7 ]] || die "expected the six archives and the checksums file in ${dir}, found ${#files[@]} files"

  tag_commit="$(remote_tag_commit "${repo}" "${tag}")"
  [[ "${tag_commit}" == "${built_commit}" ]] || die "tag ${tag} now names ${tag_commit}, but ${built_commit} was built; nothing is published"
  check_no_release "${repo}" "${tag}"

  notes="stateradar ${tag}, built from ${built_commit}. How to install it and verify the files (sha256sum and gh attestation verify): https://github.com/${repo}/blob/${tag}/README.md#install"
  gh release create "${tag}" "${files[@]}" --repo "${repo}" --verify-tag --draft \
    --title "${tag}" --notes "${notes}" "${flags[@]}"
  # The stored digests are compared before publishing, which catches a bad
  # or partial upload and a mismatch GitHub reports. It does not stop
  # someone who may write to the repository: a draft stays open to them
  # until it is published, after this comparison.
  want="$(local_digests "${files[@]}")"
  got="$(release_digests "${repo}" "${tag}")"
  [[ "${got}" == "${want}" ]] || die "the draft release of ${tag} holds '${got//$'\n'/, }', expected '${want//$'\n'/, }'; it stays a draft"
  gh release edit "${tag}" --repo "${repo}" --draft=false
  log "published ${tag}"
}

main "$@"
