# Developing stateradar-cli

For maintainers: building from source, the checks CI runs, the API contract
the CLI reads, and how a release is cut. Using the CLI is described in
[README.md](README.md).

## Build

Go 1.26 or later, no other dependency:

```bash
make build          # bin/stateradar
bin/stateradar version
```

`make build` stamps the version from `git describe`. A binary built another
way reports the module version Go recorded, or `dev`.

## Checks

```bash
make test           # go test -race -count=1 ./...
make lint           # golangci-lint, pinned image
make vuln           # govulncheck, pinned version
make fmt-check      # gofmt
make actionlint     # workflow lint and release workflow checks, pinned images
make shellcheck     # shell scripts, pinned image
make release-check  # GoReleaser check, snapshot build, release script and tool image tests
make ci-local       # every CI check, on a clean checkout of HEAD
```

Every target needs awk and a readable `tools/Dockerfile`: make takes the tool
images from it when it starts (see "Tool versions"), so a malformed file stops
every target, not only the Docker ones. `test`, `vuln` and `fmt-check` run
the Go toolchain. `lint`, `actionlint`, `shellcheck` and `release-check` need
Docker: they run pinned images, with
no network and the sources mounted read-only, so a local run checks with the
same releases as CI. `actionlint` and `release-check` also need jq and bash
4.4 or later, and `release-check` needs zip, unzip, tar, sha256sum and git
2.32 or later besides (its tests set `GIT_CONFIG_GLOBAL`, which git reads
since 2.32). `make ci-local` needs all of these; before it starts it checks
the bash version and that each tool is installed, not the git version.

`make ci-local` checks out `HEAD` into a temporary worktree, so uncommitted
changes play no part in what it checks (a malformed uncommitted
`tools/Dockerfile` still stops it, since make reads that file before the
script starts), and it refuses a `.github/workflows/ci.yml` whose jobs or run
steps it does not mirror. It
reads only `ci.yml`: when CI gains a job, add it to `scripts/ci-local.sh` in
the same change.

The release workflow, `.github/workflows/release.yml`, runs only for release
tags, so no CI check runs its steps. What checks it instead: `make actionlint`
lints it, refuses a `${{ }}` expression in a run script of the workflows
under `.github/workflows` (`scripts/check-workflow-expressions.sh`, which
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
the tag, so there the binary prints the tag even when `-X` missed. Last, it
runs the release scripts' guard cases.

CI runs on pull requests to `main` and `develop` only. The release workflow
runs on pushed tags that look like release versions (see
[Releases](#releases)).

### Shell scripts

Scripts in `scripts/` start with `#!/usr/bin/env bash` and
`set -euo pipefail`, do their work in a `main` function called as
`main "$@"`, use `${}` on every variable, send diagnostics to standard error
through a `log` helper, and name the tools they need beyond coreutils in a
`Requires:` line. `.shellcheckrc` enables every optional check of the pinned
shellcheck; a line that does not follow one carries a directive with a
`reason:` comment.

## The API contract

The CLI reads the StateRadar API's answers on three of the four routes a
machine API token may call:

- `POST /api/v1/drift/scan`: the upload, its multipart part and its error
  answers.
- `GET /api/v1/scans/{id}`: the scan record, its statuses and reason codes.
- `GET /api/v1/drift`: the drift record list.

`internal/api` decodes them. It ignores unknown fields, so a newer server
stays readable, but refuses a body that is not JSON, a field of the wrong
type, an unknown scan status, or a missing count a verdict depends on: such
an answer is an error (exit 1), never "no drift". An unknown reason code is
printed as a code this version does not know. A change to these routes in
the API needs this CLI checked in the same change.

## Releases

A release is a tag `vX.Y.Z` (or a pre-release `vX.Y.Z-alpha.N`, `-beta.N`,
`-rc.N`) on a commit of `main`. Pushing it starts
`.github/workflows/release.yml`, which publishes the six archives and the
checksums file described in [README.md](README.md#release-archive), each with
a GitHub artifact attestation. The version policy is in
[README.md](README.md#versions).

### Cutting a release

Release tags are pushed by hand, never by a script or a bot, and only on a
commit that is on `origin/main`.

1. Merge everything the release needs into `main` through pull requests, so
   CI ran on it.
2. Tag the commit of `origin/main` and push only that tag:

   ```bash
   git fetch origin
   git tag -a v0.1.0 -m "v0.1.0" origin/main
   git push origin refs/tags/v0.1.0
   ```

   An annotated and a lightweight tag are both accepted. A moving major tag
   such as `v1` never starts a release.
3. Watch the run of the Release workflow for the tag.
4. When it ended, verify the published files as
   [README.md](README.md#release-archive) describes, on a machine other than
   the one that pushed the tag, and check that `stateradar version` prints
   the tag.

### What the workflow does

- It runs for a pushed tag that matches `v[0-9]+.[0-9]+.[0-9]+*`, and never
  for a branch push.
- `build` (read-only token, no OIDC token) checks out the whole history and
  runs `scripts/release-tag.sh`. The script refuses any tag that is not
  `vX.Y.Z` with an optional `-alpha.N`, `-beta.N` or `-rc.N`, a tag whose
  commit is not the commit the run was started for (it moved), and a tag
  whose commit is not on `origin/main`. Refused means the run fails and
  nothing is published.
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
  `artifact-metadata: write`, which the action documents, is for the
  storage records it creates only with `push-to-registry`, which this
  workflow does not use, so it is not granted: untried until the first
  release runs), confirms through the GitHub API that the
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
to the repository can change the assets of a published release and move or
delete its tag. With the setting on, a published release's assets and its
tag are locked while the release exists; deleting the release lets the tag
be deleted, but its name cannot be used again. A replaced asset does not
match the attestation of
the original, so `gh attestation verify` fails for it unless a workflow run
of this repository attested the replacement too; nothing in the workflow
stops the change itself.

### Before the first release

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

Tags are not moved or deleted to repair a release; a fix is a new version.

- **The workflow refused the tag** (not a release version, or not on `main`):
  nothing was published. Fix the commit on `main` and tag a new version.
  The refused tag can be deleted by hand, since no release used it.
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
publication date and allows the update, so no cooldown applies there (all five
images are on Docker Hub today). A tag on a registry can be pushed again, so
an image can change without a change here, and the attestation of a release
records the commit it was built from, not the image that built it. The
actions in the workflows are pinned by version tag and updated by Dependabot
too. Among the pins it does not read, and which are updated by hand, are the
`govulncheck` version (`GOVULNCHECK_VERSION` in the `Makefile`), the Go
version of the CI jobs (`go-version` in `.github/workflows/ci.yml`) and the
runner label (`runs-on`).

The release binaries are built with the Go inside the GoReleaser image,
while `make vuln` in CI scans with the Go that `actions/setup-go` installs
(`go-version` in `.github/workflows/ci.yml`). Nothing ties the two
together, and a Go security release reaches the scan before it reaches a
GoReleaser image. After a Go security release, bump the `goreleaser` line of
`tools/Dockerfile` by hand to a release built with it, run
`make release-check`, and read the Go version the binary records with
`go version -m` on the linux binary under
`dist/`. This is a manual check; nothing enforces it.
