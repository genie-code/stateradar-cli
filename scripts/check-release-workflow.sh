#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Pins .github/workflows/release.yml, as yq parses it, to the reviewed
# content, so an accidental edit fails here instead of at the next release.
# The table below holds one row per pinned part: the whole of everything
# outside the jobs (name, trigger, permissions, concurrency, and no other key
# such as env or defaults), each job without its steps (every key, runs-on,
# timeout-minutes, permissions, needs, outputs with their expressions), and
# each step whole (every key, the action without the text after its @, with:
# and env: with their values), so a new key or value fails until its row
# changes.
# Rows that name one property come first, so the common changes fail with a
# message that says what changed: the trigger, the tokens, concurrency,
# needs, if: and continue-on-error, persist-credentials, the order of the
# steps and the attest inputs. With these pins GoReleaser and the Go
# toolchain run only in build, whose token is read-only with no OIDC token.
#
# It guards against an accidental change only, not against an author who
# edits the workflow and this table together; review is the control for
# that. It refuses a file yq cannot parse, a file with more than one
# document, a key written twice in one mapping (a key repeated through an
# alias, or in a mapping with a non-default tag, is not seen here; actionlint,
# which make actionlint runs first, reports duplicated keys too) and a YAML
# merge key (<<, which actionlint 1.7.12 reports GitHub Actions does not
# support), and a missing key, which compares as null. Aliases are
# compared as their values: yq's JSON output resolves them (probed with yq
# 4.54.3, with and without explode()).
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

# The workflow as JSON, one line per YAML document, with the paths of the
# mappings that hold a key twice and of the merge keys, both read from the
# document as written.
readonly YQ_PROGRAM='{"workflow": ., "duplicate_keys": [.. | select(tag == "!!map") | select((keys | length) != (keys | unique | length)) | path | join(".")], "merge_keys": [.. | select(key == "<<") | path | join(".")]}'

# unversioned drops everything after the @ of a step's uses:, so a Dependabot
# bump of an action needs no change here; a commit SHA or a branch name passes
# too.
readonly JQ_DEFS='def unversioned: if has("uses") then .uses |= sub("@.*$"; "") else . end;'

# One row per pinned part: what it is, a jq filter on the workflow, and the
# value it must have as JSON, separated by tabs.
# shellcheck disable=SC2016 # reason: the ${{ }} expressions and $job are pinned and jq text, not shell
readonly TABLE='
the trigger (on:)	.on	{"push":{"tags":["v[0-9]+.[0-9]+.[0-9]+*"]}}
the permissions of the workflow	.permissions	{"contents":"read"}
the concurrency	.concurrency	{"cancel-in-progress":false,"group":"release-${{ github.ref }}"}
the jobs	.jobs | keys	["build","publish"]
the permissions of build	.jobs.build.permissions	{"contents":"read"}
the permissions of publish	.jobs.publish.permissions	{"attestations":"write","contents":"write","id-token":"write"}
the needs of publish	.jobs.publish.needs | if type == "string" then [.] else . end	["build"]
the jobs and steps with if: or continue-on-error	[.jobs | to_entries[] | .key as $job | (.value | select(has("if") or has("continue-on-error")) | $job), (.value.steps[]? | select(has("if") or has("continue-on-error")) | $job + ": " + (.name // .uses // .run))]	[]
persist-credentials of the checkout steps	[.jobs[].steps[]? | select((.uses // "") | startswith("actions/checkout@")) | (.with // {})["persist-credentials"] | tostring]	["false","false"]
the steps of build	[.jobs.build.steps[] | unversioned | .uses // ("run: " + .run)]	["actions/checkout","run: scripts/release-tag.sh","run: make release-dist","actions/upload-artifact"]
the steps of publish	[.jobs.publish.steps[] | unversioned | .uses // ("run: " + .run)]	["actions/checkout","actions/download-artifact","run: scripts/check-release-dist.sh release \"${RELEASE_TAG#v}\"","actions/attest","run: scripts/publish-release.sh release"]
the inputs of the attest step	[.jobs.publish.steps[] | select((.uses // "") | startswith("actions/attest@")) | .with]	[{"subject-path":"release/stateradar_*"}]
the workflow outside its jobs	del(.jobs)	{"concurrency":{"cancel-in-progress":false,"group":"release-${{ github.ref }}"},"name":"Release","on":{"push":{"tags":["v[0-9]+.[0-9]+.[0-9]+*"]}},"permissions":{"contents":"read"}}
the job build without its steps	.jobs.build | del(.steps)	{"name":"Build","outputs":{"tag":"${{ steps.tag.outputs.tag }}"},"permissions":{"contents":"read"},"runs-on":"ubuntu-26.04","timeout-minutes":20}
the job publish without its steps	.jobs.publish | del(.steps)	{"name":"Publish","needs":"build","permissions":{"attestations":"write","contents":"write","id-token":"write"},"runs-on":"ubuntu-26.04","timeout-minutes":15}
build step 1	.jobs.build.steps[0] | unversioned	{"name":"Checkout code","uses":"actions/checkout","with":{"fetch-depth":0,"persist-credentials":false}}
build step 2	.jobs.build.steps[1] | unversioned	{"id":"tag","name":"Check the tag","run":"scripts/release-tag.sh"}
build step 3	.jobs.build.steps[2] | unversioned	{"env":{"RELEASE_TAG":"${{ steps.tag.outputs.tag }}"},"name":"Build the release files","run":"make release-dist"}
build step 4	.jobs.build.steps[3] | unversioned	{"name":"Hand the release files to the publish job","uses":"actions/upload-artifact","with":{"compression-level":0,"if-no-files-found":"error","name":"release-files","path":"dist/stateradar_${{ steps.tag.outputs.version }}_darwin_amd64.tar.gz\ndist/stateradar_${{ steps.tag.outputs.version }}_darwin_arm64.tar.gz\ndist/stateradar_${{ steps.tag.outputs.version }}_linux_amd64.tar.gz\ndist/stateradar_${{ steps.tag.outputs.version }}_linux_arm64.tar.gz\ndist/stateradar_${{ steps.tag.outputs.version }}_windows_amd64.zip\ndist/stateradar_${{ steps.tag.outputs.version }}_windows_arm64.zip\ndist/stateradar_${{ steps.tag.outputs.version }}_checksums.txt\n","retention-days":7}}
publish step 1	.jobs.publish.steps[0] | unversioned	{"name":"Checkout code","uses":"actions/checkout","with":{"persist-credentials":false}}
publish step 2	.jobs.publish.steps[1] | unversioned	{"name":"Download the release files","uses":"actions/download-artifact","with":{"name":"release-files","path":"release"}}
publish step 3	.jobs.publish.steps[2] | unversioned	{"env":{"RELEASE_TAG":"${{ needs.build.outputs.tag }}"},"name":"Check the release files","run":"scripts/check-release-dist.sh release \"${RELEASE_TAG#v}\""}
publish step 4	.jobs.publish.steps[3] | unversioned	{"name":"Attest the release files","uses":"actions/attest","with":{"subject-path":"release/stateradar_*"}}
publish step 5	.jobs.publish.steps[4] | unversioned	{"env":{"GH_TOKEN":"${{ github.token }}","RELEASE_TAG":"${{ needs.build.outputs.tag }}"},"name":"Publish the release","run":"scripts/publish-release.sh release"}
'

WORKFLOW_JSON=""

log() {
  printf 'check-release-workflow: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# expect WHAT FILTER WANT: the jq FILTER on the workflow, as compact JSON with
# sorted keys, must equal WANT.
expect() {
  local what="${1}" filter="${2}" want="${3}" got
  got="$(jq -cS "${JQ_DEFS} ${filter}" <<<"${WORKFLOW_JSON}")" || die "could not read ${what} from the workflow"
  want="$(jq -cS . <<<"${want}")" || die "the table's value for ${what} is not JSON"
  [[ "${got}" == "${want}" ]] || die "${what} is ${got}, expected ${want}"
}

main() {
  [[ "$#" -eq 2 ]] || die "usage: scripts/check-release-workflow.sh WORKFLOW IMAGE"
  local file="${1}" image="${2}" dir name uid gid parsed documents what filter want rows=0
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
  expect "the merge keys" '.merge_keys' '[]'
  WORKFLOW_JSON="$(jq -c .workflow <<<"${parsed}")"

  while IFS=$'\t' read -r what filter want; do
    if [[ -n "${what}" ]]; then
      expect "${what}" "${filter}" "${want}"
      rows=$((rows + 1))
    fi
  done <<<"${TABLE}"
  log "${file} matches the ${rows} rows of the reviewed shape"
}

main "$@"
