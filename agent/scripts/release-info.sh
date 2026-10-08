#!/usr/bin/env bash
# Says what a tag releases, for the release workflow: one name=value on each
# line, the way GitHub Actions takes the outputs of a step.
#
# Usage:   agent/scripts/release-info.sh TAG
#   TAG  as in agent/v1.2.3 or agent/v1.2.3-rc.1; the commit it stands for
#        is the one that is checked out
#
# A tag of another form is refused, and so is a commit that is not on the
# main branch of origin: a release is made from main and from nothing else.
#
# What it prints:
#   version     1.2.3
#   prerelease  true for a version with a suffix, as in 1.2.3-rc.1, else false
#   latest      true when this is the newest version without a suffix among
#               the tags agent/v*, this one counted in: only then does the
#               release become what "latest" names. A fix for an older
#               version, released after a newer one, does not.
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
commit="$(git -C "$ROOT" rev-parse HEAD)"
if ! git -C "$ROOT" merge-base --is-ancestor "$commit" origin/main 2>/dev/null; then
  echo "release-info.sh: the commit $commit is not on origin/main, and a release is made from main" >&2
  exit 1
fi
prerelease=false
latest=false
if [[ "$version" == *-* ]]; then
  prerelease=true
else
  newest="$(
    {
      git -C "$ROOT" tag -l 'agent/v*' | sed -n 's#^agent/v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$#\1#p'
      echo "$version"
    } | sort -V | tail -n 1
  )"
  if [ "$newest" = "$version" ]; then
    latest=true
  fi
fi
go="$(sed -n 's/^ARG GO_VERSION=//p' "$ROOT/agent/Dockerfile")"
if ! [[ "$go" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "release-info.sh: agent/Dockerfile names no Go version in a line that starts with ARG GO_VERSION=" >&2
  exit 1
fi
echo "version=$version"
echo "prerelease=$prerelease"
echo "latest=$latest"
echo "commit=$commit"
echo "built=$(date -u -d "@$(git -C "$ROOT" log -1 --format=%ct)" +%Y-%m-%dT%H:%M:%SZ)"
echo "go=$go"
