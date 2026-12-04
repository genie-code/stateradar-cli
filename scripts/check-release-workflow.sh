#!/usr/bin/env bash
#
# Pins the shape of .github/workflows/release.yml that the release's safety
# rests on, so an accidental edit fails here instead of at the next release:
#
# - it runs for pushed tags matching the release glob and for nothing else;
# - the workflow's token is read-only, build's token is read-only with no
#   OIDC token, and publish has exactly contents, id-token and attestations
#   write; with the steps below, GoReleaser and the Go toolchain run only in
#   build, where no write or OIDC token exists;
# - publish needs build; one run per tag at a time, and a later run does not
#   cancel one in progress;
# - every checkout step keeps persist-credentials false;
# - no job or step has an if: or continue-on-error;
# - the steps of both jobs are exactly the reviewed sequence (action names
#   without their version, run scripts verbatim): build checks the tag with
#   scripts/release-tag.sh before anything else runs, and publish checks the
#   files before attesting them, attests all of them, and publishes last.
#
# It guards against an accidental change, not against an author who edits
# the workflow and this check together; review is the control for that. It
# parses the YAML with yq and refuses a file yq cannot parse, a file with
# more than one document or a duplicated key, and a missing key (a missing
# value compares as null).
#
# Usage: scripts/check-release-workflow.sh WORKFLOW IMAGE
#   WORKFLOW  the release workflow
#   IMAGE     the yq image (the Makefile passes its pinned YQ_IMAGE)
#
# Requires: bash 4.4+, docker (daemon running) and jq.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'check-release-workflow: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
export LC_ALL=C

# shellcheck disable=SC2016 # reason: the ${{ }} expression is the literal value pinned
readonly WANT_CONCURRENCY='{"cancel-in-progress":false,"group":"release-${{ github.ref }}"}'
readonly WANT_TRIGGER='{"push":{"tags":["v[0-9]+.[0-9]+.[0-9]+*"]}}'
readonly WANT_BUILD_STEPS='["actions/checkout","run: scripts/release-tag.sh","run: make release-dist","actions/upload-artifact"]'
# shellcheck disable=SC2016 # reason: the run script is pinned verbatim, its variable included
readonly WANT_PUBLISH_STEPS='["actions/checkout","actions/download-artifact","run: scripts/check-release-dist.sh release \"${RELEASE_TAG#v}\"","actions/attest-build-provenance","run: scripts/publish-release.sh release"]'

WORKFLOW_JSON=""

log() {
  printf 'check-release-workflow: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# The workflow as JSON, one line per YAML document, aliases resolved, with
# the paths of the mappings that hold a key twice.
readonly YQ_PROGRAM='explode(.) | {"workflow": ., "duplicate_keys": [.. | select(tag == "!!map") | select((keys | length) != (keys | unique | length)) | path | join(".")]}'

# expect WHAT FILTER WANT: the jq FILTER on the workflow, as compact JSON with
# sorted keys, must equal WANT.
expect() {
  local what="${1}" filter="${2}" want="${3}" got
  got="$(jq -cS "${filter}" <<<"${WORKFLOW_JSON}")" || die "could not read ${what} from the workflow"
  want="$(jq -cS . <<<"${want}")"
  [[ "${got}" == "${want}" ]] || die "${what} is ${got}, expected ${want}"
}

main() {
  [[ "$#" -eq 2 ]] || die "usage: scripts/check-release-workflow.sh WORKFLOW IMAGE"
  local file="${1}" image="${2}" dir name uid gid parsed documents
  [[ -f "${file}" && ! -L "${file}" ]] || die "${file} must be a regular file, not missing or a symlink"
  dir="$(dirname "${file}")"
  name="$(basename "${file}")"
  uid="$(id -u)"
  gid="$(id -g)"
  # A relative mount source keeps the path out of docker's CSV mount syntax.
  parsed="$(cd "${dir}" && docker run --rm --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges --user "${uid}:${gid}" --workdir /w \
    --mount "type=bind,source=./${name},target=/w/workflow.yml,readonly" \
    "${image}" -o=json -I=0 "${YQ_PROGRAM}" workflow.yml)" || die "could not parse ${file} as YAML"
  documents="$(jq -s length <<<"${parsed}")" || die "could not read the parsed ${file}"
  [[ "${documents}" == "1" ]] || die "${file} holds ${documents} YAML documents, expected one"
  WORKFLOW_JSON="${parsed}"

  expect "the duplicated keys" '.duplicate_keys' '[]'
  WORKFLOW_JSON="$(jq -c .workflow <<<"${parsed}")"

  expect "the trigger (on:)" '.on' "${WANT_TRIGGER}"
  expect "the workflow's permissions" '.permissions' '{"contents":"read"}'
  expect "the concurrency" '.concurrency' "${WANT_CONCURRENCY}"
  expect "the jobs" '.jobs | keys' '["build","publish"]'
  expect "the permissions of build" '.jobs.build.permissions' '{"contents":"read"}'
  expect "the permissions of publish" '.jobs.publish.permissions' '{"attestations":"write","contents":"write","id-token":"write"}'
  expect "the needs of publish" '.jobs.publish.needs | if type == "string" then [.] else . end' '["build"]'
  # shellcheck disable=SC2016 # reason: $job is a jq variable
  expect "the jobs and steps with if: or continue-on-error" \
    '[.jobs | to_entries[] | .key as $job | (.value | select(has("if") or has("continue-on-error")) | $job), (.value.steps[]? | select(has("if") or has("continue-on-error")) | $job + ": " + (.name // .uses // .run))]' '[]'
  expect "persist-credentials of the checkout steps" \
    '[.jobs[].steps[]? | select((.uses // "") | startswith("actions/checkout@")) | (.with // {})["persist-credentials"] | tostring]' '["false","false"]'
  expect "the steps of build" '[.jobs.build.steps[] | if has("uses") then (.uses | sub("@.*$"; "")) else "run: " + .run end]' "${WANT_BUILD_STEPS}"
  expect "the steps of publish" '[.jobs.publish.steps[] | if has("uses") then (.uses | sub("@.*$"; "")) else "run: " + .run end]' "${WANT_PUBLISH_STEPS}"
  expect "the inputs of the attest step" '[.jobs.publish.steps[] | select((.uses // "") | startswith("actions/attest-build-provenance@")) | .with]' '[{"subject-path":"release/stateradar_*"}]'
  log "${file} has the reviewed shape"
}

main "$@"
