# The GitHub Action

`genie-code/stateradar-cli` is also a GitHub Action (`action.yml` at the root
of this repository). It installs the CLI from a release of this repository,
checks the download before anything from it runs, and either runs one drift
scan or leaves the checked binary on `PATH` for your own steps.

It is a composite action of two `bash` steps and uses no other action. Its
scripts are in [`action/`](../action).

What ran on GitHub-hosted runners, and what did not, is in
[What was tried](#what-was-tried).

## Two ways to use it

**Pipe the state (recommended).** With `install-only: 'true'` the Action
installs and checks the CLI and adds its directory to `PATH`. Your own step
then pipes the state into it, so neither the Action nor the CLI writes the
state to the runner's disk:

```yaml
- uses: genie-code/stateradar-cli@v0.2.0
  with:
    install-only: 'true'

# ... check out, set up Terraform, sign in to the state backend ...

- name: Scan the state
  env:
    STATERADAR_API_TOKEN: ${{ secrets.STATERADAR_API_TOKEN }}
    STATERADAR_PROJECT_ID: ${{ vars.STATERADAR_PROJECT_ID }}
  run: |
    set -euo pipefail
    terraform state pull | stateradar scan --wait --fail-on-drift
```

**Let the Action scan a file.** Without `install-only`, the Action runs the
scan itself on a state file an earlier step wrote. That puts the state on the
runner's disk for as long as the file exists; write it under `RUNNER_TEMP`
with `umask 077` and remove it in an `if: always()` step, as
[the nightly example](../examples/github-actions/nightly.yml) does. In
exchange you get the outputs and the step summary below.

```yaml
- id: scan
  uses: genie-code/stateradar-cli@v0.2.0
  with:
    project-id: ${{ vars.STATERADAR_PROJECT_ID }}
    api-token: ${{ secrets.STATERADAR_API_TOKEN }}
    state-file: ${{ runner.temp }}/terraform.tfstate
```

Two complete templates are in [`examples/github-actions`](../examples/github-actions):
a scan after a Terraform apply (piped) and a nightly scan from a schedule
(state file, reports drift without failing). They are checked with
actionlint and by this repository's tests. Both were also run once on
GitHub, with changes for the trial: a fake API in the job, a local state
file instead of a state backend, and a manual trigger where the post-apply
example runs on a push.

If you use `hashicorp/setup-terraform`, set `terraform_wrapper: false` in
the job that scans. Its wrapper is on by default and copies the standard
output of each `terraform` command into step outputs, which for
`terraform state pull` is the whole state.

## Inputs

| Input | Default | Meaning |
|-------|---------|---------|
| `version` | the CLI release this Action tag ships with (`0.2.0` for `v0.2.0`) | The CLI release to install, without the `v`: `X.Y.Z` or `X.Y.Z-alpha.N`, `-beta.N`, `-rc.N`. |
| `install-only` | `'false'` | `'true'`: install, check, add to `PATH`, no scan. `'false'`: run the scan. |
| `project-id` | | The project to scan, digits. Required for a scan, refused with `install-only: 'true'`. |
| `api-token` | | The project's machine API token. Pass it from a secret. Required for a scan, refused with `install-only: 'true'`. |
| `state-file` | | Path of a regular, readable state file. Required for a scan, refused with `install-only: 'true'`. |
| `api-url` | | The StateRadar address. Empty or left out: `STATERADAR_API_URL` when the job sets it, else the CLI's default, `https://app.stateradar.io`. |
| `fail-on-drift` | `'true'` | `'true'` fails the step with exit code 2 when the scan found drift. |
| `timeout` | `'15m'` | Bound for the whole scan: a whole number and `s`, `m` or `h`, at most five digits. |

GitHub does not enforce `required` for the inputs of a composite action, so
the Action checks them itself, before anything is downloaded. A scan without
`state-file`, `project-id` or `api-token` fails the step rather than turning
into an install that looks like a passed drift check. `state-file` is
refused when it is empty, is `-`, starts with `-` (write `./-name` for such a
file), holds a line break, or is not a readable regular file. Error messages
name the input and do not print its value.

With `install-only: 'true'` the Action runs no scan, so it also does not use
`api-url`, `fail-on-drift` and `timeout`; it ignores them rather than
refusing them.

Set `api-url`, `version` and `state-file` from configuration you trust, such
as literal values or repository variables, not from event data or
`workflow_dispatch` inputs: `api-url` decides where the token is sent,
`version` can select an older attested release, and `state-file` names the
file that is uploaded.

**For a deployment other than the default, make sure that the scan gets your
address**, as a non-empty `api-url` or a non-empty `STATERADAR_API_URL` in the
job. The Action treats an empty `api-url` like one that was left out, and
GitHub's
[contexts reference](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts)
says that a configuration variable that has not been set gives an empty
string. So with `api-url: ${{ vars.NAME }}`, no such variable and no
`STATERADAR_API_URL` in the job, the scan sends the token and the state to the
default address. A literal address in the workflow avoids that.

A `STATERADAR_API_URL` that is set but empty stops the scan with an error in
CLI releases after `v0.2.0`, and selects the default address in releases up to
and including `v0.2.0`. This applies when `api-url` is empty or left out, and
to your own step after `install-only` when it passes no `--api-url`.

## Outputs

Every output is a value the Action produced or checked itself; no string
from the server or from the state becomes an output.

| Output | Value |
|--------|-------|
| `cli-version` | The installed version (the checked `version` input). |
| `exit-code` | The exit code of `stateradar scan`: 0 to 3 when the CLI finished (see the README's exit codes); another value, such as 126, 127 or 128 plus a signal number, means it did not. |
| `outcome` | One of `accepted`, `completed`, `partial`, `drift_found`, `incomplete`, `failed`, `cancelled`, `error`, or `unknown` for any other value. |
| `scan-status` | One of `queued`, `running`, `completed`, `partial`, `failed`, `cancelled`, or `unknown`. |
| `scan-id` | Digits, at most 15; a longer id leaves it empty. |
| `drifted-count`, `total-resources`, `findings-total` | Digits, at most 12 each. |
| `report-file` | Path of the JSON report (`--format json`), in a directory the Action made under `RUNNER_TEMP` with mode 700. The runner empties `RUNNER_TEMP` at the end of the job. |

`drift_found` is reported only with `fail-on-drift: 'true'`. With
`'false'`, a scan that found drift has another outcome: `completed`,
`partial`, `failed`, `cancelled`, or `error` when the drift records could
not be read. So read `drifted-count` together with `outcome`:

- a `drifted-count` above 0 means drift was found, whatever the outcome;
- 0 with the outcome `completed` means the scan found no drift in what it
  compared (resource types it does not support are not compared);
- 0 with any other outcome, or an empty count, is not a clean result.

When the CLI wrote no report the Action can read (exit code 1 before a scan
result existed), only `exit-code` and `report-file` of the scan step's
outputs are set. A number that is
missing or not digits leaves its output empty.

The report file holds server and state text as the CLI wrote it. A step that
reads it has to treat every decoded string as untrusted, as the README's
"What the CLI sends and keeps" describes.

### Using the outputs in a script

Pass outputs to a `run:` script through `env:` and quote the variable. Do
not write `${{ steps.scan.outputs.outcome }}` inside the script: the runner
pastes the value into the script text before the shell reads it. The
outputs here are words and digits, but the habit keeps a later change from
turning into script injection:

```yaml
- name: Report drift
  env:
    OUTCOME: ${{ steps.scan.outputs.outcome }}
    DRIFTED: ${{ steps.scan.outputs.drifted-count }}
  run: printf 'StateRadar: outcome %s, %s resources drifted\n' "${OUTCOME}" "${DRIFTED}"
```

The same holds for `actions/github-script`: pass the value through `env:`
and read `process.env.OUTCOME` in the script, rather than placing an
expression inside `script:`. GitHub's
[secure use reference](https://docs.github.com/en/actions/reference/security/secure-use)
describes the pattern.

## Exit codes in a workflow

The scan step exits with the CLI's exit code, so 1 (an error), 2 (drift,
with `fail-on-drift: 'true'`) and 3 (the scan failed or was cancelled, or
ended partial under the gate) fail the step. The outputs and the summary
are written before it exits, and a later step with `if: always()` can read
the outputs. To report drift without failing the job, set
`fail-on-drift: 'false'`; exit codes 1 and 3 still fail it, and a partial
scan passes. To keep the job
going whatever happens, add `continue-on-error: true` to the step and read
`steps.<id>.outputs.exit-code` in a later step.

## The step summary

A scan adds a step summary: the exit code, the outcome, the scan's status
and counts, up to 20 resource types that failed (with up to 5 failure codes
each) and up to 20 unsupported ones, and up to 20 of the detected drift
records with up to 5 changes each, all in the report's order, and how many
it left out. Values from the server and the state are
cut to 120 characters; control and line-break characters, and some
invisible format characters such as directional marks and the byte order
mark (the list is `unsafe` in [`action/summary.jq`](../action/summary.jq)),
are shown as `\u` escapes; and the whole block is in a code fence longer
than any run of backticks in it, so its text is not rendered as markdown. The summary stays
well under GitHub's limit of 1 MiB for one step.

## What the install step checks

In this order, in a directory it makes under `RUNNER_TEMP` with mode 700:

1. The inputs, the runner (see [Runners](#runners)) and the tools it needs.
   Anything unexpected stops the step before anything is downloaded.
2. `gh release download` fetches the archive for the runner and the
   release's checksums file, and nothing else.
3. The archive's sha256 must equal its one line in the checksums file,
   whose lines must all have the form the release writes.
4. `gh attestation verify` with `--repo genie-code/stateradar-cli`,
   `--cert-identity` naming the release workflow at the tag of the version,
   and `--deny-self-hosted-runners`, as the README's "Release archive"
   section does by hand.
5. The archive must hold exactly `LICENSE`, `README.md` and `stateradar`;
   only `stateradar` is unpacked, by name, and must be a regular file.

A failure at any point stops the step, and the binary has not run. The
binary's sha256 is passed to the scan step, which checks it again before it
runs the binary.

What this proves is what the README's "Release archive" section says about
the same two checks: the archive is the file the release workflow of this
repository built and attested at that tag, on a GitHub-hosted runner. It does
not show that the code is safe or free of defects.

What it does not protect against: the steps that run before the Action in
the same job. They run as the same user and can already change what runs
here, for example by changing the Action's files on disk, by setting
`BASH_ENV` or `PATH` through `GITHUB_ENV`, or by replacing the binary after
it was checked (with `install-only`, the binary later steps find on `PATH`).
The Action narrows the window for the last one in its own scan step and does
not defend against the rest; run the scan in a job whose earlier steps you
trust.

## What each step receives

- **Install step:** `GH_TOKEN` set to the job's `github.token`, for `gh`
  only, and the inputs except `api-token` and `api-url`; of the token it
  learns only whether it is set. `STATERADAR_API_TOKEN` is set empty for this step, and
  the step refuses to run if it holds a value anyway.
- **Scan step:** `STATERADAR_API_TOKEN` from `api-token`, the inputs it
  uses, and the binary's path and sha256 from the install step. It runs
  only when the install step succeeded and `install-only` is `'false'`. The
  token is passed in the environment, not on the command line, and the
  Action does not print it.

## Permissions

The install step reads public data of this repository with the job's
`github.token`: a release (`gh release download`) and the archive's
attestation (`gh attestation verify`, which reads it from the GitHub API and
refuses to run without a token). It writes nothing to GitHub, and it needed
no permission to be granted. In a private repository on github.com, the
install and both checks passed in a job with `permissions: contents: read`,
in a job with no `permissions:` block (the repository's default token was
read-only), and in a job with `permissions: {}`, whose token had only
`Metadata: read`. `attestations: read` was not needed. Organization or
enterprise policies on the token were not tried.

The examples keep `permissions: contents: read` for `actions/checkout`.

The scan step uses no GitHub permission; it talks to StateRadar with the
API token.

## Runners

- **Supported:** Linux and macOS, on `X64` and `ARM64` (`RUNNER_OS`,
  `RUNNER_ARCH`), on github.com. The scripts are written for bash 3.2, the
  bash of the macOS images.
- **Refused before any download:** Windows, any other OS or architecture,
  and GitHub Enterprise Server (`GITHUB_SERVER_URL` other than
  `https://github.com`).
- **Self-hosted runners** need `bash`, `gh` 2.93.0 or later, `jq` 1.6 or
  later, `tar` with gzip, `sha256sum` or `shasum`, `od`, `tr`, `wc`,
  `mktemp`, `sort` and `ls`. None was tried.
- **Container jobs** (`container:`) need the same tools in the image, and CA
  certificates. An `ubuntu:24.04` container with `ca-certificates`, `jq` and
  `gh` from GitHub's own package repository worked, including a
  `state-file` under `${{ runner.temp }}`. The plain `ubuntu:24.04` image
  stops at the install step with `gh is required on the runner`. In a
  container job your own `run:` steps default to `sh`, not `bash`: give a
  step that uses `set -o pipefail`, such as the piped scan above,
  `shell: bash`. The trial set `bash` for the whole job.

Why `gh` 2.93.0: the install step runs `gh attestation verify` with the
job's token. Up to 2.92.0 that command also sent the token to
`tuf-repo.github.com`, which is not a GitHub API endpoint
([GHSA-8xvp-7hj6-mcj9](https://github.com/cli/cli/security/advisories/GHSA-8xvp-7hj6-mcj9),
rated high). Releases from 2.49.0 and before 2.67.0 could also exit 0 although no
attestation of the expected type matched
([GHSA-fgw4-v983-mgp8](https://github.com/cli/cli/security/advisories/GHSA-fgw4-v983-mgp8)),
and the step relies on that exit code. The step does not check the version
of `gh`, so keep it current on your own runners and images. The hosted
images of the trial had `gh` 2.98.0 or later.

## Problem matchers

The CLI's output can reach the runner's problem matchers, and the Action
does not change that. In a job where any problem matcher is registered while
the scan runs, assume that any string from the server or from the state, in
the report or in the progress and error lines on standard error, can be
printed in a line that matches. The runner can then create an annotation with
a message the server chose and perform filesystem operations on a path the
server chose; the README's "What the CLI sends and keeps" describes what is
known, from the runner's source, and that list is not complete.

- The Action writes the report to a file, which the matchers do not read,
  but the CLI's standard error still goes to the log, so this does not
  remove the exposure.
- The Action does not remove matchers. A matcher stays registered for the
  rest of the job, and removing one also drops the job's own annotations
  from it in later steps.
- The reliable mitigation is to scan in a job with no problem matcher
  registered while the scan runs. A matcher registered by an earlier step,
  by an action's `pre` step, or by the same step can apply. For example,
  `actions/setup-go` registers one (owner `go`) on every run. Check the
  setup actions of the scanning job.
- Where that is not possible, the workflow can run
  `echo "::remove-matcher owner=<owner>::"` for each owner after the last
  step that registers it and before the scan, at the cost above.

### Installing with `go install` instead

The Action installs a release archive and needs no Go toolchain. A workflow
that installs the CLI with `go install` (the README's other install path)
needs `actions/setup-go` first, and setup-go registers the `go` matcher, so
the scan then runs with a matcher registered. Such a workflow can build the
binary in another job and pass it on as an artifact, or remove the matcher
as above. A binary from `go install` is not attested.

## Pinning a version

Pin a full release tag, such as `genie-code/stateradar-cli@v0.2.0`. The tag
fixes both the Action's scripts and, through the `version` default, the CLI
it installs.

For convenience a moving tag `v0` points at the latest `0.x` release. It is
moved by hand after each release is published and checked, so it can lag
behind the newest release, and following it means taking new Action code
without a review on your side. A `v1` tag does not exist; one may follow
after a 1.0 release.

Setting `version` to an older or newer CLI release installs that release
with the same checks. Only `0.2.0` was installed on a runner; the Action's
tests use made-up releases and a local build of the CLI.

## What was tried

### On GitHub-hosted runners

In December 2026 the Action at `v0.2.0` ran from a private repository on
github.com (runner 2.338.2). Jobs that scanned used a fake API on
`127.0.0.1` inside the job instead of a StateRadar deployment, and a local
Terraform state instead of a state backend. Each trial workflow ran once.

- On `ubuntu-22.04`, `ubuntu-24.04`, `ubuntu-24.04-arm`, `macos-15` and
  `macos-15-intel`: scans of a state file that ended with no drift, with
  drift, with a failed scan, with a refused upload and with hostile text
  from the server, with the outputs checked after each; and `install-only`
  followed by a piped `terraform state pull`. The `jq` of these images was
  1.6, 1.7 or 1.8.2 and `gh` 2.98.0 or 2.106.0. On the macOS images the
  `bash` on `PATH` was `/bin/bash` 3.2.57. Every image had `sha256sum`, so
  the `shasum` fallback was not used.
- Outputs were read by a later step after exit codes 1, 2 and 3 with
  `continue-on-error: true`, and after exit code 2 with only `if: always()`.
- Server text shaped like workflow commands (`::error::`, `##[error]`)
  produced no annotation (the only error annotations were for the exit
  codes), and the step summary showed the hostile text inside one code
  block. This did not test [problem matchers](#problem-matchers).
- With `STATERADAR_API_TOKEN` set for the whole job, the install step ran
  and the scan step sent the `api-token` input.
- `action/set-output.sh` wrote twelve awkward values (line breaks, lines
  like a delimiter or a workflow command, `%0A`, carriage returns,
  non-ASCII) that the runner read back byte for byte, and refused a value
  holding its delimiter prefix.
- The token permissions in [Permissions](#permissions), the container jobs
  in [Runners](#runners), both examples, and `@v0`, which installed 0.2.0.

### On a Linux machine only

- The Action's scripts against a stand-in for `gh`, made-up release files
  built with `tar` and `sha256sum`, a stand-in binary that prints report
  fixtures written by the CLI's own JSON writer, and files standing in for
  `GITHUB_OUTPUT`, `GITHUB_ENV`, `GITHUB_PATH` and `GITHUB_STEP_SUMMARY`,
  read with a model of the runner's parsing of them
  (`scripts/test-action.sh`).
- An install of a locally built release archive of the CLI through the
  same scripts, and a run of that real binary through the scan step.
- The examples with actionlint, and the shape of `action.yml` with a
  structural check.

### Not tried

Self-hosted runners; GitHub Enterprise Server; a real StateRadar deployment
or state backend; a `version` other than 0.2.0; the `schedule` and `push`
triggers of the examples; token policies of an organization or enterprise.
