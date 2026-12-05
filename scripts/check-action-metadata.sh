#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Pins action.yml, as yq parses it, to the reviewed shape, so an accidental
# edit fails here: a composite action of exactly two steps, install then
# scan, each with its whole definition pinned (its env with every
# expression, its shell, its run and the scan step's if:), so neither the
# StateRadar token nor any other input moves to another step unnoticed, and
# no step uses another action. It pins the inputs with their defaults
# (api-token has none), the outputs and their expressions, and that every
# input and output has a description. The version input's default is not
# in the table, which would need a change for every release; it must be a
# string, the same value scripts/action-version.sh reads from the text, which
# is the reader scripts/release-tag.sh compares with a release tag.
#
# Each EXAMPLE is a workflow of examples/github-actions: every step that
# uses this action must name it at the tag of that default
# (genie-code/stateradar-cli@vX.Y.Z), pass only inputs action.yml declares,
# and give api-token, when it does, from a secret expression; an example
# that uses the action nowhere is refused.
#
# It guards against an accidental change only, not against an author who
# edits action.yml and this table together; review is the control for that.
# As scripts/check-release-workflow.sh does, it refuses a file yq cannot
# parse, more than one YAML document, a key written twice in one mapping and
# a YAML merge key.
#
# Usage: scripts/check-action-metadata.sh ACTION IMAGE [EXAMPLE...]
#   ACTION   the action metadata, action.yml
#   IMAGE    the yq image (the Makefile passes its pinned YQ_IMAGE)
#   EXAMPLE  example workflows that use the action
#
# Requires: bash 4.4+, docker (daemon running) and jq.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'check-action-metadata: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit
export LC_ALL=C

readonly YQ_PROGRAM='{"document": ., "duplicate_keys": [.. | select(tag == "!!map") | select((keys | length) != (keys | unique | length)) | path | join(".")], "merge_keys": [.. | select(key == "<<") | path | join(".")]}'

# One row per pinned part: what it is, a jq filter on action.yml, and the
# value it must have as JSON, separated by tabs.
# shellcheck disable=SC2016 # reason: the ${{ }} expressions are pinned text, not shell
readonly TABLE='
the top-level keys	keys	["description","inputs","name","outputs","runs"]
the runs without their steps	.runs | del(.steps)	{"using":"composite"}
the ids of the steps	[.runs.steps[] | .id]	["install","scan"]
the steps that use an action	[.runs.steps[] | select(has("uses")) | .uses]	[]
the steps with continue-on-error	[.runs.steps[] | select(has("continue-on-error")) | .id]	[]
the env of the install step	.runs.steps[0].env	{"GH_TOKEN":"${{ github.token }}","STATERADAR_API_TOKEN":"","INPUT_VERSION":"${{ inputs.version }}","INPUT_INSTALL_ONLY":"${{ inputs.install-only }}","INPUT_PROJECT_ID":"${{ inputs.project-id }}","INPUT_API_TOKEN_SET":"${{ inputs.api-token != '"''"' }}","INPUT_STATE_FILE":"${{ inputs.state-file }}","INPUT_FAIL_ON_DRIFT":"${{ inputs.fail-on-drift }}","INPUT_TIMEOUT":"${{ inputs.timeout }}"}
the install step	.runs.steps[0] | del(.env)	{"name":"Install the StateRadar CLI","id":"install","shell":"bash","run":"bash \"${GITHUB_ACTION_PATH}/action/install.sh\"\n"}
the if: of the scan step	.runs.steps[1].if	"inputs.install-only == '"'false'"'"
the env of the scan step	.runs.steps[1].env	{"STATERADAR_API_TOKEN":"${{ inputs.api-token }}","INPUT_PROJECT_ID":"${{ inputs.project-id }}","INPUT_STATE_FILE":"${{ inputs.state-file }}","INPUT_API_URL":"${{ inputs.api-url }}","INPUT_FAIL_ON_DRIFT":"${{ inputs.fail-on-drift }}","INPUT_TIMEOUT":"${{ inputs.timeout }}","STATERADAR_BINARY":"${{ steps.install.outputs.binary }}","STATERADAR_BINARY_SHA256":"${{ steps.install.outputs.binary-sha256 }}"}
the scan step	.runs.steps[1] | del(.env)	{"name":"Run the StateRadar drift scan","id":"scan","if":"inputs.install-only == '"'false'"'","shell":"bash","run":"bash \"${GITHUB_ACTION_PATH}/action/scan.sh\"\n"}
the inputs and their defaults	.inputs | map_values(del(.description)) | .version |= del(.default)	{"version":{},"install-only":{"default":"false"},"project-id":{},"api-token":{},"state-file":{},"api-url":{},"fail-on-drift":{"default":"true"},"timeout":{"default":"15m"}}
the inputs without a description	[.inputs | to_entries[] | select((.value.description | type) != "string") | .key]	[]
the outputs	.outputs | map_values(.value)	{"cli-version":"${{ steps.install.outputs.cli-version }}","exit-code":"${{ steps.scan.outputs.exit-code }}","outcome":"${{ steps.scan.outputs.outcome }}","scan-id":"${{ steps.scan.outputs.scan-id }}","scan-status":"${{ steps.scan.outputs.scan-status }}","drifted-count":"${{ steps.scan.outputs.drifted-count }}","total-resources":"${{ steps.scan.outputs.total-resources }}","findings-total":"${{ steps.scan.outputs.findings-total }}","report-file":"${{ steps.scan.outputs.report-file }}"}
the outputs without a description	[.outputs | to_entries[] | select((.value.description | type) != "string") | .key]	[]
the type of the version default	.inputs.version.default | type	"string"
'

# The steps of an example workflow that use this action, and what each one
# does wrong; empty when they are all right.
# shellcheck disable=SC2016 # reason: $version and $inputs are jq variables
readonly EXAMPLE_PROGRAM='
[.jobs[]?.steps[]? | select((.uses // "") | startswith("genie-code/stateradar-cli"))] as $uses
| if ($uses | length) == 0 then ["no step uses genie-code/stateradar-cli"]
  else [$uses[]
    | (if .uses == ("genie-code/stateradar-cli@v" + $version) then empty
       else "it uses " + .uses + ", not genie-code/stateradar-cli@v" + $version end),
      ((.with // {}) | keys - $inputs | if length == 0 then empty else "it passes inputs action.yml does not declare: " + join(", ") end),
      ((.with // {})["api-token"] // null
       | if . == null or (type == "string" and test("^\\$\\{\\{ secrets\\.[A-Za-z0-9_]+ \\}\\}$")) then empty
         else "its api-token is not a ${{ secrets.NAME }} expression" end)]
  end'

DOCUMENT_JSON=""

log() {
  printf 'check-action-metadata: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# parse FILE IMAGE: sets DOCUMENT_JSON to the file as JSON, after refusing
# duplicated keys, merge keys and more than one document.
parse() {
  local file="${1}" image="${2}" dir name uid gid parsed documents got
  [[ -f "${file}" && ! -L "${file}" ]] || die "${file} must be a regular file, not missing or a symlink"
  dir="$(dirname "${file}")"
  name="$(basename "${file}")"
  uid="$(id -u)"
  gid="$(id -g)"
  # A relative mount source keeps the path out of docker's CSV mount syntax.
  parsed="$(cd "${dir}" && docker run --rm --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges --user "${uid}:${gid}" --workdir /w \
    --mount "type=bind,source=./${name},target=/w/document.yml,readonly" \
    "${image}" -o=json -I=0 "${YQ_PROGRAM}" document.yml)" || die "could not parse ${file} as YAML"
  documents="$(jq -s length <<<"${parsed}")" || die "could not read the parsed ${file}"
  [[ "${documents}" == "1" ]] || die "${file} holds ${documents} YAML documents, expected one"
  got="$(jq -c '[.duplicate_keys, .merge_keys]' <<<"${parsed}")" || die "could not read the parsed ${file}"
  [[ "${got}" == "[[],[]]" ]] || die "${file} has duplicated keys or merge keys (as [duplicated, merge]): ${got}"
  DOCUMENT_JSON="$(jq -c .document <<<"${parsed}")"
}

# expect WHAT FILTER WANT: the jq FILTER on action.yml, as compact JSON with
# sorted keys, must equal WANT.
expect() {
  local what="${1}" filter="${2}" want="${3}" got
  got="$(jq -cS "${filter}" <<<"${DOCUMENT_JSON}")" || die "could not read ${what} from action.yml"
  want="$(jq -cS . <<<"${want}")" || die "the table's value for ${what} is not JSON"
  [[ "${got}" == "${want}" ]] || die "${what} is ${got}, expected ${want}"
}

check_action() {
  local file="${1}" what filter want rows=0 from_yaml from_text
  while IFS=$'\t' read -r what filter want; do
    if [[ -n "${what}" ]]; then
      expect "${what}" "${filter}" "${want}"
      rows=$((rows + 1))
    fi
  done <<<"${TABLE}"
  from_yaml="$(jq -r '.inputs.version.default' <<<"${DOCUMENT_JSON}")"
  from_text="$("$(dirname "${BASH_SOURCE[0]}")/action-version.sh" <"${file}")" ||
    die "scripts/action-version.sh cannot read the version default of ${file}, so a release could not be tagged"
  [[ "${from_text}" == "${from_yaml}" ]] || die "scripts/action-version.sh reads ${from_text@Q}, yq reads ${from_yaml@Q}"
  VERSION="${from_text}"
  INPUTS="$(jq -c '.inputs | keys' <<<"${DOCUMENT_JSON}")"
  log "${file} matches the ${rows} rows of the reviewed shape and installs ${VERSION} by default"
}

check_example() {
  local file="${1}" problems
  problems="$(jq -r --arg version "${VERSION}" --argjson inputs "${INPUTS}" "${EXAMPLE_PROGRAM} | .[]" <<<"${DOCUMENT_JSON}")" ||
    die "could not read the steps of ${file}"
  [[ -z "${problems}" ]] || die "${file}: ${problems//$'\n'/; }"
}

VERSION=""
INPUTS=""

main() {
  [[ "$#" -ge 2 ]] || die "usage: scripts/check-action-metadata.sh ACTION IMAGE [EXAMPLE...]"
  local action="${1}" image="${2}" example
  shift 2
  parse "${action}" "${image}"
  check_action "${action}"
  for example in "$@"; do
    parse "${example}" "${image}"
    check_example "${example}"
  done
  log "$# example workflow(s) use the action at v${VERSION} with declared inputs only"
}

main "$@"
