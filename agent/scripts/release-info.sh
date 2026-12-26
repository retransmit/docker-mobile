#!/usr/bin/env bash
# Says what a tag releases, for the release workflow: one name=value on each
# line, the way GitHub Actions takes the outputs of a step.
#
# Usage:   agent/scripts/release-info.sh TAG
#   TAG  as in agent/v1.2.3 or agent/v1.2.3-rc.1; it must be a tag of this
#        checkout that names the commit that is checked out
#
# A tag of another form is refused, and so is a commit that is not on the
# main branch of origin: a release is made from main and from nothing else.
#
# What it prints:
#   version     1.2.3
#   prerelease  true for a version with a suffix, as in 1.2.3-rc.1, else false
#   latest      true when this is the newest version without a suffix among
#               the tags agent/v* that are on origin/main: only then may the
#               release become what "latest" names. A fix for an older
#               version, tagged after a newer one, is not. (release-tag.sh
#               asks again when it moves the name, against what "latest"
#               names by then.)
#   commit      the full id of the commit that is checked out
#   built       the time of that commit, as 2026-10-08T09:10:11Z
#   go          the Go that agent/Dockerfile names for release builds
#
# Needs git, in a checkout that knows origin/main and the tags.
set -euo pipefail
export LC_ALL=C

TAG="${1:?usage: release-info.sh TAG}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

version="${TAG#agent/v}"
if [ "$version" = "$TAG" ] || ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "release-info.sh: the tag \"$TAG\" is not of the form agent/v1.2.3 or agent/v1.2.3-rc.1" >&2
  exit 1
fi
go="$(sed -n 's/^ARG GO_VERSION=//p' "$ROOT/agent/Dockerfile")"
if ! [[ "$go" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "release-info.sh: agent/Dockerfile names no Go version in a line that starts with ARG GO_VERSION=" >&2
  exit 1
fi
commit="$(git -C "$ROOT" rev-parse HEAD)"
if ! git -C "$ROOT" merge-base --is-ancestor "$commit" origin/main 2>/dev/null; then
  echo "release-info.sh: the commit $commit is not on origin/main, and a release is made from main" >&2
  exit 1
fi
tagged="$(git -C "$ROOT" rev-parse -q --verify "refs/tags/$TAG^{commit}" || true)"
if [ "$tagged" != "$commit" ]; then
  echo "release-info.sh: the tag \"$TAG\" does not name the commit that is checked out ($commit)" >&2
  exit 1
fi
# Each value is had first, so that a git that fails stops the script here
# and does not leave a value out or let one through.
when="$(git -C "$ROOT" log -1 --format=%ct)"
built="$(date -u -d "@$when" +%Y-%m-%dT%H:%M:%SZ)"
released="$(git -C "$ROOT" tag -l --merged origin/main 'agent/v*')"
prerelease=false
latest=false
if [[ "$version" == *-* ]]; then
  prerelease=true
else
  newest="$(
    {
      sed -n 's#^agent/v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$#\1#p' <<<"$released"
      echo "$version"
    } | sort -V | tail -n 1
  )"
  if [ "$newest" = "$version" ]; then
    latest=true
  fi
fi
echo "version=$version"
echo "prerelease=$prerelease"
echo "latest=$latest"
echo "commit=$commit"
echo "built=$built"
echo "go=$go"
