# Developing stateradar-cli

For maintainers: building from source, the checks CI runs, the API contract
the CLI reads, the GitHub Action, and how a release is cut. Using the CLI is described in
[README.md](README.md).

## Design decisions and reviews

Cross-component architecture, product boundaries, security principles and
operational requirements are in the `stateradar-docs` repository
(https://github.com/genie-code/stateradar-docs), which is private. A change
that settles a durable decision records it in the same change: here when it
concerns this component only, there otherwise.

Every change gets at least one independent review of the exact commit before it
merges, and a high-risk change gets more.

## Build

Go 1.26 or later, no other dependency:

```bash
make build          # bin/stateradar
bin/stateradar version
```

`make build` stamps the version from `git describe`. A binary built another
way reports the module version Go recorded, or `dev`.

The module uses the Go standard library only, which keeps the supply chain
small; adding a dependency needs a reason.

## Checks

```bash
make test           # go test -race -count=1 ./...
make test-isolated  # the same in a container with no network and no home directory
make run-isolated   # a scan by the CLI there, against a fake API
make isolation-check # proof that the isolation holds
make lint           # make spelling, then golangci-lint, pinned image
make spelling       # American English in the tracked files
make vuln           # govulncheck, pinned version
make fmt-check      # gofmt
make actionlint     # workflow and example lint, release workflow and action.yml checks, pinned images
make shellcheck     # shell scripts of scripts/ and action/, pinned image
make release-check  # GoReleaser check, snapshot build, release script, tool image and Action tests
make action-check   # the Action's tests alone, against the dist/ of a release-check
make ci-local       # every CI check, on a clean checkout of HEAD
```

Every target needs awk and a readable `tools/Dockerfile`: make takes the tool
images from it when it starts (see "Tool versions"), so a malformed file stops
every target, not only the Docker ones. `test`, `test-isolated`,
`run-isolated`, `vuln` and `fmt-check` run the Go toolchain (the two isolated
ones only to ask its version). `test-isolated`, `run-isolated` and
`isolation-check` need Docker and GNU tar. `lint`, `spelling`, `actionlint`,
`shellcheck` and `release-check` need Docker: they run pinned images, with the
sources mounted read-only and, except for the download of the spelling tool
([Spelling](#spelling)), no network, so a local run checks with the same
releases as CI. `spelling`, and so `lint`, also needs bash 4.4 or later, git
2.38 or later, GNU tar, GNU sed, `xargs` and network access. `actionlint` and
`release-check` also need jq and bash 4.4 or later, and `release-check` needs
zip, unzip, tar, sha256sum, od, tr and git 2.32 or later besides (its tests set
`GIT_CONFIG_GLOBAL`, which git reads since 2.32), and, except on a runner GitHub
hosts, bubblewrap (`bwrap`), which exists for Linux only ([Isolated
runs](#isolated-runs)). `isolation-check` needs it too. `make ci-local` needs
all of these; before it starts it checks the bash version and that each tool is
installed, not the git version.

`make ci-local` checks out `HEAD` into a temporary worktree, so uncommitted
changes play no part in what it checks (a malformed uncommitted
`tools/Dockerfile` still stops it, since make reads that file before the
script starts), and it refuses a `.github/workflows/ci.yml` whose jobs or run
steps it does not mirror. It runs the tests as `make test-isolated`, after
`make isolation-check`. It
reads only `ci.yml`: when CI gains a job, add it to `scripts/ci-local.sh` in
the same change.

The release workflow, `.github/workflows/release.yml`, runs only for release
tags, so no CI check runs its steps. What checks it instead: `make actionlint`
lints it, refuses a `${{ }}` expression in a run script of the workflows
under `.github/workflows`, of `action.yml` and of the example workflows
(`scripts/check-workflow-expressions.sh`, which
reads the YAML as text; its header lists forms known not to be read, not a
complete list), and
compares the release workflow, as yq parses it, with a reviewed table
(`scripts/check-release-workflow.sh`); the text after the `@` of an action
reference is not compared, so a bump to a newer version tag passes, and so
would a commit SHA or a branch name. `make release-check` builds a
snapshot with its GoReleaser configuration and runs test cases of the
scripts the workflow calls and of the two workflow checks
(`scripts/test-release-scripts.sh`). The workflow check guards against an
accidental change, not against an author who changes the workflow and the
check together; review is the control for that.

The test cases pin the guards they name. They do not pin every line of the
scripts or every call from a `Makefile` recipe, so a recipe that stops
calling a check script, or a GoReleaser setting such as `-trimpath`, can
change without a test failing. Review is the control for those.

`make release-check` runs `goreleaser check` on `.goreleaser.yaml` and a
snapshot build of the six release archives into `dist/`, then checks the
file names, the checksums file, that each archive holds exactly `LICENSE`,
`README.md` and the binary as regular files, and that the linux binary of
the Docker host's architecture prints the snapshot version
(`stateradar v0.0.0-snapshot`). That last check is where a mistyped `-X`
path shows: the snapshot is built without `.git`, so nothing else stamps a
version. A release build has `.git`, and Go stamps the module version from
the tag, so there the binary prints the tag even when `-X` missed. Then it
runs the release scripts' guard cases, and last the Action's tests (see
[The GitHub Action](#the-github-action)).

CI runs on pull requests to `main` and `develop` only. The release workflow
runs on pushed tags that look like release versions (see
[Releases](#releases)).

Every Go file and shell script starts with a `Copyright 2026 Genie Code` line
and an `SPDX-License-Identifier: Apache-2.0` line (after the `#!` line in a
script); a new file needs the same. A made-up domain name in a test or an
example is under `example.com`.

### Spelling

Write American English everywhere. A name that an outside system defines, and
a value that an earlier version used, is quoted as it is.

`make spelling`, which `make lint` and so CI's `Lint` job run first, runs
[misspell](https://github.com/golangci/misspell) (`MISSPELL_VERSION` in the
`Makefile`, `-locale US`, with the words of `scripts/spelling-words.csv`) on
the tracked files, Go files included. It first tests itself
(`scripts/test-check-spelling.sh`). It needs Docker, bash 4.4 or later, git
2.38 or later, GNU tar, GNU sed, `xargs` and network access: Go downloads and
builds misspell in a container on the machine's network that is given no file
of the repository; it runs in containers with no network.

It does not read files or directories named like env files (`.env*`, `*.env`,
`*.env.*`), `go.sum`, symlinks, its word and allow lists, or what misspell
skips. It reads an ASCII apostrophe as a double quote, since misspell takes one
as part of a word. misspell can miss a word glued to a digit or to an ASCII
letter such as a format verb's (`colour2`, `%scolour`), a lowercase word right
after a backslash, words inside camelCase and other mixed case, URLs, email
addresses or dotted lowercase names, what follows a URL up to the next space,
and, after a slash at the start of a line or after a space, a tab, `(`, `[` or
another slash, the rest of that word or of the brackets on that line. It knows
only the British spellings of its own US list and of the word list; one in
neither is added to the word list, which every StateRadar repository keeps a
copy of, so it is changed in all of them. All of this, as well as file and
directory names, commit messages, pull request and ticket text and idioms,
stays with review. The check also refuses most typos misspell knows.

A line that has to keep its spelling is added to `scripts/spelling-allow.txt`
as `path:line`, the line exactly as the file holds it; a finding prints that
entry. It allows every line of that file with exactly that text, and no other
line, and an entry that no finding uses fails the check. Never widen an
exception to a word. A colon in the name of a file the check reads fails it,
since one entry could then name lines of two files.

### Isolated runs

The CLI's default address is the production deployment, so a run that loses
its `--api-url` in a test, or by hand, sends its request there. `make test`
and a binary started directly run as you, with your network, home directory
and environment. Anyone reviewing a change, and any automation that runs the
code on a developer machine, uses the isolated ways instead:

```bash
make test-isolated
scripts/run-isolated.sh go test -race -run TestScan ./internal/cli/
make run-isolated
scripts/run-isolated.sh scripts/with-fake-api.sh stateradar scan --wait --format json /tmp/state.tfstate
```

- `scripts/run-isolated.sh` runs a command in a container of the official
  `golang` image of this machine's exact Go release, with no network
  interface but its own loopback. The command gets no standard input.
- `scripts/run-sandboxed.sh` runs a command with this machine's programs in a
  bubblewrap sandbox without a network. `scripts/test-action.sh`,
  `scripts/test-release-scripts.sh` and `scripts/test-tool-images.sh` start
  themselves in it for the cases that start no container, so there the
  Action's scripts, the release scripts and the snapshot's real binary run in
  it. Without bubblewrap they fail. On a runner GitHub hosts (`GITHUB_ACTIONS` is `true` and
  `RUNNER_ENVIRONMENT` is `github-hosted`) they run without the sandbox: that
  machine exists for one job.

Both give the command a read-only copy of the working tree at `/src`
(`scripts/export-tree.sh`: tracked files and untracked ones git does not
ignore), a writable `/tmp` and only the variables `scripts/isolated-entry.sh`
lists; to set another, start the command with `env NAME=value`. The home
directory, `.git`, the sockets of this machine and the variables of the
caller are not there. Files and directories named `.env`, `.env.*`, `*.env`,
`*.env.*`, `.envrc` or `.envrc.*` are left out by name even when git tracks them;
`env.example` stays. A file under any other name that git does not ignore is
copied, whatever it holds. The sandbox also sees this machine's programs and
libraries (`/usr` and, where they are directories of their own, `/bin`,
`/sbin`, `/lib` and `/lib64`) and `dist/`, all read-only.

Before the command starts, `scripts/isolated-entry.sh` checks from the inside
that `lo` is the only interface, that there is no IPv4 route, that a
connection to a literal outside address is refused as unreachable, that there
is no mount it does not know, that there are no capabilities and
`no_new_privs` is set, that the PID namespace is its own, that `/tmp` is
empty, and that the source holds no `.git` and no file with one of the names
above. Another answer ends the run before the command. It does not check the
user, seccomp, the other namespaces or mounts at or below `/dev`, `/proc` and
`/sys`.

`make isolation-check` (`scripts/check-isolation.sh`) starts a listener on this
machine, checks that a container on this machine's network (`--network host`)
and this machine itself reach it, and that the same probe gets the kernel's
"Network is unreachable" through both scripts and sees none of the files and
variables planted for it. It then runs `isolated-entry.sh` in containers that
each break one of the rules it checks, which must all be refused. Its messages
never repeat what the probe printed: before it starts a container, it runs
itself against stand-ins for Docker and bubblewrap that print a planted value
and make its checks fail, and looks for that value in its own output. It needs
no other host.

The listener is a process in a container on this machine's network, bound to
one address, the one this machine has on Docker's default bridge network
(which must be enabled), at a free port the kernel picks. It answers every
connection with its container's name and reads nothing. This machine can
connect to it, and so can a container or another host that has a route to that
address, unless a firewall forbids it. It is removed when the script ends, and
ends by itself after ten minutes if a killed script left it. Checks that run
at the same time have a port each, and each accepts only its own listener's
name.

The check also shows, with a stand-in for `go`, that `make test` is refused in
[isolation mode](#isolation-mode) before it starts `go` and starts it
otherwise, and that a scan through `with-fake-api.sh` reaches the fake API.

The local checks must not disturb the network of the machine they run on,
which other work uses at the same time. For a container on a bridge network,
Docker's default, it adds a network interface to the machine and removes it
again when the container ends, and other programs on the machine can see such
changes. So the containers the `Makefile` and `scripts/` start get
`--network none`, another container's network or `--network host`, and none
publishes a port. That is the means, not a rule of its own: a check that cannot
do without a bridge network needs a reason and a review. Before it starts a
container, `check-isolation.sh` fails if one that it or `run-isolated.sh` would
start has another network, as its stand-in for Docker sees it.
`scripts/test-action.sh` reads what `make -n` prints for the check targets it
names, and fails for a line there that starts with `docker run`, `create` or
`build` and lacks `--network none`. Both guard against an accidental change;
for the containers other scripts start, review is the control, except those of
`check-spelling.sh`, which its self-test reads.

`make ci-local` runs the isolation check of the commit it checks. A branch cut
before that check kept off bridge networks still runs the old one, so rebase
it onto `main` first.

This guards against mistakes, not against code written to escape a container
or a sandbox, and nothing stops a test or a binary from being started without
it. What `make ci-local` still runs directly on this machine, with its network
and your files:

- `make vuln`, which downloads and runs govulncheck.
- `check-spelling.sh` and `test-check-spelling.sh`, with the git, tar and sed
  they call; misspell itself runs only in containers.
- `check-isolation.sh`, and `run-isolated.sh` and `run-sandboxed.sh` up to
  where the container or sandbox starts.
- The other check scripts of `make actionlint` and `make release-check`:
  `check-workflow-expressions.sh`, `check-version-references.sh`,
  `check-release-dist.sh`, and `check-release-workflow.sh`,
  `check-action-metadata.sh` and `check-release-binary.sh`, which start a
  container with no network. The test cases of these last three run on this
  machine too. None of them runs the CLI's binary outside a container.
- The recipes of the Makefile and `ci-local.sh` itself.

#### Running the CLI isolated

`scripts/with-fake-api.sh` builds the CLI inside the container, starts a fake
API there on 127.0.0.1:8080 (`internal/fakeapi`), runs the command it is given
and exits with its status. The command finds `stateradar` on `PATH`, a small
made-up state in `/tmp/state.tfstate`, and the CLI's address, token and
project variables set for the fake API, the token a made-up one. Without a
command it runs `stateradar scan --wait /tmp/state.tfstate`. The command gets
no standard input; `bash -c '...'` runs several commands, or a pipe.

The fake API answers the three requests of a scan with fixed data: one drifted
resource out of two. It checks neither the token nor the upload, so it shows
what the CLI does with an answer, not what a deployment would answer. Outside
an isolated run the script starts nothing.

#### Isolation mode

`STATERADAR_REQUIRE_ISOLATION=1`, exported in a shell or by the tool that
starts commands, makes `make` refuse the target that runs the tests on this
machine, before it starts `go`:

| To | Isolated command | Refused in isolation mode |
|---|---|---|
| run the tests | `make test-isolated`, or `scripts/run-isolated.sh go test ...` for some of them | `make test` |
| run the CLI | `make run-isolated`, or `scripts/run-isolated.sh scripts/with-fake-api.sh COMMAND` | no target runs it |
| validate a commit | `make ci-local`, which runs the tests isolated | |

Any other value than `0` refuses too, `true` or `no` included; unset, blank and
`0` leave `make test` as it is. For one command that is meant to run on this machine,
set it to `0` there:

```bash
STATERADAR_REQUIRE_ISOLATION=0 make test
```

That is for an operation the owner of the environment asked for. No file or
script may set it that way to run the code; the isolation check sets it to try
the target with a stand-in for `go`.

The refusal of `make test` is all the mode enforces. The rest is an
instruction: to choose the isolated command, and to use the override only when
asked. `go test`, `go run` and a built binary are not refused and run with the
environment of the shell that starts them; a CLI started that way without an
address uses the production deployment. `docker run` is not refused either. The
mode guards against
an accident, not against someone who turns it off. It is a setting of the
build tooling, which the CLI does not read, so `env.example` does not list it.

### Shell scripts

Scripts in `scripts/` start with `#!/usr/bin/env bash` and
`set -euo pipefail`, do their work in a `main` function called as
`main "$@"`, use `${}` on every variable, send diagnostics to standard error
through a `log` helper, and name the tools they need beyond coreutils in a
`Requires:` line. `.shellcheckrc` enables every optional check of the pinned
shellcheck; a line that does not follow one carries a directive with a
`reason:` comment.

The Action's scripts in `action/` follow the same rules but are written for
bash 3.2, the bash of the macOS runner images: no associative arrays,
`mapfile`, `${var,,}`, `${var@Q}`, `inherit_errexit` or `[[ -v`, and no
expansion of an empty array under `set -u`. Inside a command substitution
`set -e` is off unless `inherit_errexit` is set, which bash 3.2 lacks, so the
scripts use a substitution only as a plain assignment, whose exit status
`set -e` sees, or with its own `||` check.
`scripts/test-action.sh` looks for a list of bash 4 constructs, which is not
a proof; no bash 3.2 runs in CI.

### Branch rules on `main`

The repository ruleset `protect main` applies to the default branch, `main`,
with these settings:

- A pull request is required, with no approval. Its allowed merge methods are
  squash and rebase.
- These status checks are required from GitHub Actions, on a branch that is up
  to date with `main`: `Lint`, `Release Build Check`, `ShellCheck`, `Test`,
  `Vulnerability Scan` and `Workflow Lint`.
- Force pushes and deletion are blocked.
- The bypass list is empty. A repository admin can still edit or disable the
  ruleset.

Whether the ruleset refuses a local merge and push of an up-to-date pull
request with passing checks was not tried. A skipped job counts as passed, and
what the checks run comes from the pull request itself, so the ruleset does not
stop a pull request from weakening its own checks; review is the control for
that.

The required checks are listed by job name. A pull request that renames or
removes one of these jobs cannot merge until the ruleset is changed. A new job
is not required until it is added to the ruleset. Change the ruleset and this
list as part of the same work.

## The GitHub Action

`action.yml` is a composite action of two `bash` steps that use no other
action. Its user documentation is [docs/github-action.md](docs/github-action.md);
the GitLab job is described in [docs/gitlab-ci.md](docs/gitlab-ci.md).

- `action/inputs.sh` checks the inputs, `action/install.sh` downloads and
  checks the release archive (install step), `action/scan.sh` runs the scan
  (scan step), `action/report.sh` turns the JSON report into outputs and a
  summary with `action/summary.jq`, `action/set-output.sh` writes one output
  with a random delimiter, and `action/sha256.sh` prints a file's sha256 with
  `sha256sum` or `shasum`.
- `examples/github-actions/` and `examples/gitlab-ci/` hold templates. The
  GitHub ones are linted by `make actionlint`; no check runs them.
- `scripts/check-action-metadata.sh` (in `make actionlint`) compares
  `action.yml`, as yq parses it, with a reviewed table: which step gets the
  token, the inputs and outputs, the steps' commands. It also refuses an
  example that uses the Action at another version than the `version`
  default, passes an input `action.yml` does not declare, or gives
  `api-token` as anything but a `${{ secrets.NAME }}` expression.
- `scripts/check-version-references.sh` (in `make actionlint`) refuses a
  `genie-code/stateradar-cli@vX.Y.Z` in `README.md` or `docs/` and a
  `STATERADAR_CLI_VERSION` in the GitLab template that is not the `version`
  default.
- `scripts/test-action.sh` (in `make release-check` and `make action-check`,
  sandboxed as [Isolated runs](#isolated-runs) says)
  runs the scripts against a stand-in for `gh`, made-up release files and a
  stand-in binary, installs and runs the snapshot's real linux binary from
  `dist/` when the machine is linux on amd64 or arm64, runs
  `check-action-metadata.sh` on changed copies of `action.yml` and the
  examples, and checks that the `Makefile` runs these checks.
- The report fixtures in `internal/report/testdata/action/` are written by
  the CLI's own report writers. `go test ./internal/report` fails when they
  differ; after a deliberate change of the report, rewrite them with
  `go test ./internal/report -run TestActionFixtures -update-action-fixtures`
  and review the diff. The same package pins the report keys and JSON types
  the Action reads, and `internal/cli` compares the Action's lists of
  outcomes and scan statuses with the CLI's constants.

The `version` input's default is the CLI release the Action installs. A
release tag must equal it (`scripts/release-tag.sh` refuses the tag
otherwise, see [Cutting a release](#cutting-a-release)). Keep it a
single-quoted value on its own line: `scripts/action-version.sh` reads it as
text, with bash and git only, and refuses any other layout.

The Action treats every string that comes from the server or the CLI as
untrusted, and a change to it keeps that:

- it takes results only from the CLI's exit code and JSON report
  (`--format json`);
- outputs have fixed names, hold values the scripts made, mapped or checked
  themselves, and are written with a random delimiter;
- nothing from the report goes to `GITHUB_ENV` or `GITHUB_PATH`;
- decoded strings from the report go only to the step summary, inside a code
  fence, with control and some invisible characters escaped. The CLI's
  standard error still reaches the step log, guarded by the CLI itself.

Keep the problem matcher limits, in
[docs/github-action.md](docs/github-action.md#problem-matchers) and the README,
worded as general bounds. The effects they name are examples: do not turn them
into "only" or "never" claims about which strings match or when a file is
named, since reviews found inputs that made narrower claims false.

## The API contract

The CLI reads the StateRadar API's answers on three of the five routes a
machine API token may call:

- `POST /api/v1/drift/scan`: the upload, its multipart part and its error
  answers.
- `GET /api/v1/scans/{id}`: the scan record, its statuses, reason codes and
  warning codes (`warnings`, which the upload's answer holds too).
- `GET /api/v1/drift`: the drift record list.

The CLI does not call the other two: `GET /api/v1/drift/{id}`, and
`POST /api/v1/scans/{id}/cancel`, which a token may use only for a scan it
started itself.

`internal/api` decodes them. It ignores unknown fields, so a newer server
stays readable, but refuses a body that is not JSON, a field of the wrong
type, an unknown scan status, or a missing count a verdict depends on: such
an answer is an error (exit 1), never "no drift". An unknown reason or warning
code is printed as a code this version does not know, and a record without
`warnings`, as an older server sends it, has none. A change to these routes in
the API needs this CLI checked in the same change.

Text from the server is untrusted. A new way of printing it goes through the
same guards as the existing ones: token redaction (`internal/redact`), control
character escaping (`report.Sanitize`, or `escapeControls` for the JSON
report) and the workflow command guard (`report.NeutralizeCommands`, or
`NeutralizeJSONCommands` for JSON). `::stop-commands::` is not used as that
guard: it would corrupt `--format json` output, and how it treats standard
error is not verified.

A new kind of transport error is tried again only by adding it to
`transportNote` (`internal/client/transient.go`) with a test. A wait between
tries goes through `pause`, which gives up rather than pass `--timeout`.

## Environment variables

Every variable of the CLI starts with `STATERADAR_`: it runs inside CI jobs,
where a shorter name could collide with another tool's. The names are
constants in `internal/cli/config.go`, and the CLI reads them through
`Environment.LookupEnv`. [`env.example`](env.example) is their template. A
change that adds, renames or removes a variable, or changes its meaning,
default, format, validation, accepted values or whether it is required,
changes `env.example` in the same change, with the README's flag table and the
help text in `internal/cli/usage.go` where they name it. Generic
operating-system and SDK variables are not listed there.

A required variable has an active `NAME=value` line, with an empty value for
the token. An optional one is written `#NAME=value`, with no space after the
`#` and none in the value, so that loading a copy of the template leaves a
value the shell already holds alone. An active empty line would replace that
value, and a scan would then stop with an error before it sends anything,
unless a flag supplies the value. Any other comment, `# NAME=value` included,
is prose and declares nothing.

For the token and the project, empty and not set are alike. For the address
they are not: an empty `--api-url`, or an empty `STATERADAR_API_URL` when the
flag is not given, is an error, and only when neither is given does the default
apply (`deploymentAddress` in `internal/cli/config.go`). The token and the state
go to that address, so falling back to the default would send those of a
dedicated deployment to the wrong one, as releases up to and including `v0.2.0`
do. Keep empty and not set apart in any change to how the address is read.

`TestEnvTemplate` (`internal/cli/env_template_test.go`, part of `go test
./...`) compares the template with the Go sources. It takes as a variable
every string literal that is a `STATERADAR_` name as a whole (capital
letters, digits and `_`), in any `.go` file under the module root that is not
a test, outside `testdata`, `vendor`, nested modules and names starting with
`.` or `_`. It fails when:

- a variable has neither an active line nor a `#NAME=value` one;
- a variable in `requiredNames` has no active line;
- either kind of line names a variable no source has, or one listed already;
- a line is not blank, a comment or `NAME=value`, with `NAME` in capital
  letters and no space before the `=` (an `export` prefix is refused);
- a variable whose name holds `TOKEN`, `SECRET`, `PASSWORD` or `KEY` has a
  value, or a value holds both `://` and `@` (credentials in a URL), on an
  active line or on a commented one, `#NAME=value` or `# NAME=value`.

`requiredNames`, in the same file, lists the variables that resolving a scan's
configuration and reading its token need when no flag replaces them.
`TestRequiredNamesAreWhatAScanNeeds` calls those two steps,
`resolveScanConfig` and `readToken`, and fails when they need a variable the
list lacks or do not need one it holds. It runs no scan, so it does not see a
requirement enforced anywhere else.

`TestEnvTemplateLoad_KeepsTheSelectedEndpoint`
(`env_template_load_unix_test.go`, built on Unix only) loads the template in a
shell and checks which address `resolveScanConfig` then selects: an exported
one, the default when none is exported, and the one of `--api-url` over an
exported one. It makes no request.

Other tests of `internal/cli` do run scans. `loopback_only_test.go` makes
`http.DefaultTransport`, which the client clones, refuse every address that is
not a loopback IP address while that package's tests run, so a scan that
selected another address does not reach it. This covers that transport in that
package only.

What `TestEnvTemplate` does not cover:

- names without the prefix, built by concatenation or formatting, or read by
  a dependency;
- that a literal it found is really read, or that a variable is still read
  while its name stays in the sources;
- defaults, descriptions, formats, or which of a flag and a variable wins;
- an optional variable written as an active line; for `STATERADAR_API_URL` the
  endpoint test above fails then;
- shell syntax in a value: the check takes the text after `=` as it stands,
  quotes included, while a shell that loads a copy of the template interprets
  quotes, expansions and command substitutions;
- the Action's scripts and CI YAML, the GitLab template included;
- secrets in general: it is not a secret scanner. What it prints holds no value
  and no refused line, but it does hold names as the lines spell them: capital
  letters, digits and `_` before a `=` are shown whatever they are.

Review is the control for those. Do not give a source file a name that
matches `*.env.*`, such as `load.env.go`: git ignores it as an environment
file, so it would be built on your machine and never committed.

## Releases

A release is a tag `vX.Y.Z` (or a pre-release `vX.Y.Z-alpha.N`, `-beta.N`,
`-rc.N`) on a commit of `main`. Pushing it starts
`.github/workflows/release.yml`, which publishes the six archives and the
checksums file described in [README.md](README.md#release-archive), each with
a GitHub artifact attestation. The version policy is in
[README.md](README.md#versions).

The CLI is installed from a release archive, verified as the README describes,
or with `go install`. A container image, cosign signatures and an SBOM are not
built; they wait until a customer asks. The user documentation states only that
no container image is published.

### Cutting a release

Release tags are pushed by hand, never by a script or a bot, and only on a
commit that is on `origin/main`.

1. Merge everything the release needs into `main` through pull requests, so
   CI ran on it. One of them sets the version about to be tagged in every
   file that names it:
   - the `version` default in `action.yml` (`0.2.0` for `v0.2.0`; for a
     pre-release such as `v0.2.0-rc.1`, `0.2.0-rc.1`);
   - `genie-code/stateradar-cli@v<version>` in
     `examples/github-actions/*.yml` and in `docs/github-action.md` (and in
     `README.md` and any other file under `docs/`, should one name a
     version there);
   - `STATERADAR_CLI_VERSION` in `examples/gitlab-ci/stateradar.gitlab-ci.yml`.

   The install lines in `README.md` (`VERSION=<version>`,
   `go install ...@v<version>` and the `stateradar v<version>` it reports)
   name it too; no check covers those, so update them by hand.

   `make actionlint` fails until the references it checks match the default
   (`scripts/check-action-metadata.sh` for the GitHub examples,
   `scripts/check-version-references.sh` for the rest). The release workflow
   refuses a tag whose version differs from that default, and nothing is
   published.
2. Tag the commit of `origin/main` and push only that tag:

   ```bash
   git fetch origin
   git tag -a vX.Y.Z -m "vX.Y.Z" origin/main
   git push origin refs/tags/vX.Y.Z
   ```

   An annotated and a lightweight tag are both accepted. A moving major tag
   such as `v0` does not match the workflow's tag pattern, so it does not
   start a release.
3. Watch the run of the Release workflow for the tag.
4. When it ended, verify the published files as
   [README.md](README.md#release-archive) describes, on a machine other than
   the one that pushed the tag, and check that `stateradar version` prints
   the tag. The workflow writes fixed release notes; add any change in
   behavior since the previous release to them by hand.
5. For a release (not a pre-release), move the moving tag `v0` to it, so
   `genie-code/stateradar-cli@v0` uses it. Only after step 4 passed:

   ```bash
   git fetch --no-tags origin refs/tags/vX.Y.Z:refs/tags/vX.Y.Z &&
     git rev-parse 'vX.Y.Z^{commit}' &&
     git tag -f -a v0 -m "v0 -> vX.Y.Z" 'vX.Y.Z^{commit}' &&
     git push --force origin refs/tags/v0
   git ls-remote origin refs/tags/vX.Y.Z 'refs/tags/vX.Y.Z^{}' refs/tags/v0 'refs/tags/v0^{}'
   ```

   The `&&` chain stops before the push if the fetch is refused, as it is when
   a local `vX.Y.Z` differs from the remote one. The fetch takes only the
   release tag: `git fetch origin --tags` fails on a clone that holds an older
   `v0` (`would clobber existing tag`).

   The last command must show the same commit for `vX.Y.Z^{}` and `v0^{}`
   (for a lightweight `vX.Y.Z`, its own line). `v0` stays on the 0.x line;
   a `v1` tag starts with a 1.0 release.

   The repository's tag ruleset on `v*` restricts creating, updating and
   deleting these tags, `vX.Y.Z` included, and blocks force pushes to them.
   An organization admin's push goes through the bypass with a `Bypassed rule
   violations` notice, as when `v0` was made (December 2026) and when `v0.3.0`
   was pushed and `v0` moved to its commit. No push of `v0` started a release
   run. A push without the bypass was not tried and is expected to be refused.
   A repository admin can still edit or disable the ruleset. A refused scratch
   tag was deleted through the same bypass (December 2026).

### What the workflow does

- It runs for a pushed tag that matches `v[0-9]+.[0-9]+.[0-9]+*`, and never
  for a branch push.
- `build` (read-only token, no OIDC token) checks out the whole history and
  runs `scripts/release-tag.sh`. The script refuses any tag that is not
  `vX.Y.Z` with an optional `-alpha.N`, `-beta.N` or `-rc.N`, a tag whose
  commit is not the commit the run was started for (it moved), a tag
  whose commit is not on `origin/main`, and a tag whose version is not the
  `version` default in that commit's `action.yml` (read by
  `scripts/action-version.sh`). Refused means the run fails and nothing is
  published.
- `build` then runs `make release-dist`: GoReleaser, in its pinned image with
  no network, builds the archives from the tag, refusing a dirty tree or a
  tag that does not name the checked-out commit. The archives and the
  checksums file are checked as in `make release-check` (the binary must
  print the tag; with `.git` present it does even when `-X` missed, which
  is why the snapshot check matters), and handed to `publish` as a workflow
  artifact.
- `publish` (`contents: write`, `id-token: write`, `attestations: write`)
  runs no build tool. It checks the files again, under the version of the
  same tag it publishes, attests all seven with `actions/attest` (what
  `actions/attest-build-provenance` v4 wraps; the permission
  `artifact-metadata: write`, which the action documents, is for the storage
  records it creates only with `push-to-registry`, which this workflow does
  not use, so it is not granted), confirms through the GitHub API that the
  tag still names the built commit and that the tag has no release yet,
  creates the release as a draft with the files attached, compares the
  digests GitHub stored with the files (which catches a bad or partial
  upload, not a change by someone who may write to the repository: a draft
  stays open to them until it is published), and only then publishes it. A
  pre-release, which `scripts/publish-release.sh` tells from the tag's
  suffix, is published as such and not marked latest.
- One run per tag at a time; a later run does not cancel a run in progress.

Two builds of the same tag gave byte-identical archives (tested on one
machine, from two checkout paths): `-trimpath`, the commit time as the file
times, and root as the owner in the archives. Builds on different machines
were not compared.

What the workflow does not do: it does not make a release immutable.
Without the repository's immutable releases setting, anyone who may write
to the repository can change the assets of a published release. With the
setting on, a published release's assets and its
tag are locked while the release exists; deleting the release lets the tag
be deleted, but its name cannot be used again. A replaced asset does not
match the attestation of
the original, so `gh attestation verify` fails for it unless a workflow run
of this repository attested the replacement too; nothing in the workflow
stops the change itself.

Set by hand in the repository: immutable releases, and a tag ruleset on `v*`.

### Attestations need a public repository

Artifact attestations need the repository to be public: on the GitHub Free,
Pro and Team plans they are available for public repositories only, and a
private repository needs GitHub Enterprise Cloud. A tag pushed while the
repository is private is expected to fail at the attest step (untried),
after `build` built the files. The attest step runs before
`scripts/publish-release.sh`, so no draft and no release exist then and
nothing was published; since no release used the tag, it can be deleted by
hand and pushed again once the repository is public.

### Changing the release workflow

The release workflow runs only for release tags, so a change to it, to a
script it calls, or a Dependabot bump of an action it uses is first run by
a real release. After such a change, cut a pre-release (`vX.Y.Z-rc.N`) and
verify it before the next release. A new `goreleaser` image is in the same
position: `make release-check` runs its `check` and a `--snapshot` build
only, while `make release-dist`, which the release workflow runs, first runs
it at a real release.

### When something goes wrong

Tags are not moved or deleted to repair a release (the moving `v0` aside);
a fix is a new version.

- **The workflow refused the tag** (not a release version, or not on `main`):
  nothing was published. Fix the commit on `main` and tag a new version.
  The refused tag can be deleted by hand, since no release used it.
- **The workflow refused the tag because `action.yml` installs another
  version** (its `version` default differs from the tag): nothing was
  released. Delete the refused tag by hand, merge the pull request that sets
  the default (step 1), and tag the commit that holds it.
- **A step failed for a passing reason** (a runner, network or API error):
  re-run the failed jobs. When only `publish` failed, that re-runs `publish`
  alone, which downloads the files `build` uploaded as a workflow artifact;
  the upload step keeps that artifact for 7 days (`retention-days: 7`), so
  after that re-run all jobs instead, which builds the files again from the
  tagged commit. Neither way of re-running all jobs was tried, and whether a
  re-run of all jobs inside those 7 days can upload an artifact of the same
  name again is not known. GitHub allows a re-run
  up to 30 days after the first run. If `publish` left a draft release,
  delete the draft first: `publish` refuses to publish while the tag has a
  release.
- **The workflow itself is broken**: GitHub's documentation says a re-run
  uses the same commit as the first run, the tagged one, and a run started by
  a tag push is expected to read its workflow from that commit (the page does
  not say so), so a fix on `main` is not expected to reach a re-run. Fix the
  workflow on `main` and release a new version.
- **A published release is wrong**: publish the fix as the next patch
  version and edit the bad release's notes to say so. Delete it only if it
  is harmful, since pinned downloads of it then break; with immutable
  releases on, its tag name cannot be used again.
- **`go install` of a new tag answers 404**: `proxy.golang.org` can do so for
  a while after the tag (at least 15 minutes has been seen) while an install
  with `GOPROXY=direct` works. Try again later before treating the release as
  broken.

### Tool versions

GoReleaser (`GORELEASER_IMAGE`) and the other tool images are pinned by
version tag in `tools/Dockerfile`, which nothing builds. The `Makefile` reads
each image from the `FROM` line named after its tool (`tool_image`: exactly
one line that starts with `FROM` and a space or a tab and has `AS` and the
tool's name as its last two words, which must read `FROM repository:tag AS
name`, or make stops; a line in another case or an indented one is not read;
`make release-check` runs `scripts/test-tool-images.sh` on these rules, which
tries samples of input and, at seven places (the first character, the
inside and the end of the name, the colon, the first character of the tag,
the place after a `v` and the end of the tag), every printable ASCII
character that the rule does not allow there). Dependabot
reads Dockerfiles and not a `Makefile`, which is why the pins are there. It is
expected to update the tags in its monthly grouped pull request (untried until
its first one), with a cooldown of 7 days after Docker Hub last saw the tag
pushed. Dependabot's own documentation for Docker (`docker/README.md` in
dependabot-core) says that for an image on another registry it finds no
publication date and allows the update, so no cooldown applies there (all six
images are on Docker Hub today). A tag on a registry can be pushed again, so
an image can change without a change here, and the attestation of a release
records the commit it was built from, not the image that built it. The
actions in the workflows are pinned by version tag and updated by Dependabot
too. Among the pins it does not read, and which are updated by hand, are the
`govulncheck` version (`GOVULNCHECK_VERSION` in the `Makefile`), the misspell
release (`MISSPELL_VERSION` there; its `golang` image is in
`tools/Dockerfile`), the Go version of the CI jobs (`go-version` in `.github/workflows/ci.yml`), the
runner label (`runs-on`), and the pins of the templates in `examples/`: the
actions and the runner label of `examples/github-actions` (with the
directory `/`, GitHub's documentation says Dependabot checks the workflow
files in `.github/workflows`) and the images of `examples/gitlab-ci`.

The release binaries are built with the Go inside the GoReleaser image,
while `make vuln` in CI scans with the Go that `actions/setup-go` installs
(`go-version` in `.github/workflows/ci.yml`; with `check-latest: true` the
newest patch of that version, not the copy on the runner image). Nothing ties
the two together, and a Go security release can reach the scan before it
reaches a GoReleaser image. After a Go security release, bump the `goreleaser` line of
`tools/Dockerfile` by hand to a release built with it, run
`make release-check`, and read the Go version the binary records with
`go version -m` on the linux binary under
`dist/`. This is a manual check; nothing enforces it.
