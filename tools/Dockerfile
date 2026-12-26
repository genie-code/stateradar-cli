# The tool images the Makefile runs (lint, spelling, actionlint, shellcheck,
# release-check, and release-dist, which builds the released binaries),
# pinned by version tag. Nothing builds this file: the
# Makefile reads each image from the FROM line whose stage is named after the
# tool (tool_image), and the file exists because Dependabot updates the tags
# in a Dockerfile and cannot read a Makefile. A new tool image is added here
# and read through tool_image, not written as a literal in the Makefile.
FROM golangci/golangci-lint:v2.15.0 AS golangci-lint
FROM rhysd/actionlint:1.7.12 AS actionlint
FROM mikefarah/yq:4.54.3 AS yq
FROM koalaman/shellcheck:v0.11.0 AS shellcheck
FROM goreleaser/goreleaser:v2.20.4 AS goreleaser
FROM golang:1.27-alpine AS golang
