#!/usr/bin/env bash
# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Refuses a ${{ ... }} expression inside the run script of a workflow step.
# The runner pastes an expression's value into the script before the shell
# reads it, so a value such as a tag name could run as code; a step passes
# such values through env: and quotes the variable instead. actionlint flags
# only the values it knows to be untrusted, and github.ref_name is not among
# them (tried with the pinned 1.7.12), so this check refuses every
# expression in a run script.
#
# Usage: scripts/check-workflow-expressions.sh WORKFLOW...
#
# It reads the YAML as text: a run key (run, "run" or 'run', with or without
# spaces before the colon) and every line after it indented deeper than the
# key are the script, which fits the block and plain scalars the workflows
# here use. This is not a YAML parser, and these are forms known not to be
# read, not a complete list: a step written as a flow mapping ({run: ...}), a
# run key spelled another way (with an anchor or a tag, as an explicit key,
# with escapes in a quoted name, or with a tab before the colon), a quoted
# script whose next line starts at the key's column, a script reached through
# a YAML alias, files it is not given (the Makefile passes
# .github/workflows/*.yml and *.yaml, the action's action.yml and
# examples/github-actions/*.yml, and nothing else), or code an action runs
# from an input (actions/github-script). The steps of a composite action's
# action.yml carry their run key as a workflow step does, so the same reading
# applies. It guards against an accidental expression, not against a
# determined author.
#
# Requires: bash 4.4+ and awk.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'check-workflow-expressions: bash 4.4 or later is required, this is %s\n' "${BASH_VERSION}" >&2
  exit 1
fi
shopt -s inherit_errexit

log() {
  printf 'check-workflow-expressions: %s\n' "$*" >&2
}

die() {
  log "$@"
  exit 1
}

# Prints "file:line: text" for each line of a run script that holds "${{".
run_expressions() {
  awk -v q="'" '
    function indent(line) { match(line, /^[ ]*/); return RLENGTH }
    BEGIN { run_key = "^(run|\"run\"|" q "run" q ")[ ]*:([ \t]|$)" }
    FNR == 1 { in_run = 0 }
    in_run && $0 !~ /^[[:space:]]*$/ && indent($0) <= run_col { in_run = 0 }
    in_run && /\$\{\{/ { print FILENAME ":" FNR ": " $0; next }
    in_run { next }
    {
      match($0, /^[ ]*(-[ ]+)?/)
      key_col = RLENGTH
      rest = substr($0, key_col + 1)
      if (rest ~ run_key) {
        run_col = key_col
        in_run = 1
        if (substr(rest, index(rest, ":") + 1) ~ /\$\{\{/) { print FILENAME ":" FNR ": " $0 }
      }
    }
  ' "$@"
}

main() {
  [[ "$#" -gt 0 ]] || die "usage: scripts/check-workflow-expressions.sh WORKFLOW..."
  local file found
  for file in "$@"; do
    [[ -f "${file}" ]] || die "${file} is not a file"
  done
  found="$(run_expressions "$@")"
  if [[ -n "${found}" ]]; then
    log "a run script holds a \${{ }} expression; pass the value through env: and quote the variable:"
    printf '%s\n' "${found}" >&2
    exit 1
  fi
}

main "$@"
