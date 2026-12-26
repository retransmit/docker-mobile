#!/usr/bin/env bash
# Builds what a release of the agent is made of: a static binary for each
# platform, packed with the licence, the notices of the software it is built
# from, the guide and, for Linux, the systemd unit, and a list of checksums.
# The same commit gives the same files, byte for byte, as long as it is built
# with the same Go, tar and gzip.
#
# Usage:   agent/scripts/release.sh VERSION [OUT_DIR]
#   VERSION  as in 1.2.3 or 1.2.3-rc.1, without a v in front
#   OUT_DIR  where the files go (default agent/dist); empty, or not there yet
#
# Environment:
#   COMMIT             the commit to stamp in (default: the one checked out)
#   SOURCE_DATE_EPOCH  the time to stamp in and to give the packed files, in
#                      seconds since 1970 (default: the time of that commit)
#
# Without both settings the commit is asked of git, and a checkout that has
# changes which are not committed is refused: the files would name a commit
# they were not built from.
#
# Needs go, GNU tar, gzip and sha256sum, and git unless both settings are
# given. It runs on Linux.
set -euo pipefail
# Names sort the same way whatever the language of the machine, so that the
# checksums come out in the same order.
export LC_ALL=C

VERSION="${1:?usage: release.sh VERSION [OUT_DIR]}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${2:-$ROOT/agent/dist}"

if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "release.sh: the version \"$VERSION\" is not of the form 1.2.3 or 1.2.3-rc.1" >&2
  exit 2
fi
if [ -z "${COMMIT:-}" ] || [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
  if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
    echo "release.sh: the checkout has changes that are not committed, and a release is built from a commit" >&2
    exit 2
  fi
fi
COMMIT="${COMMIT:-$(git -C "$ROOT" rev-parse HEAD)}"
EPOCH="${SOURCE_DATE_EPOCH:-$(git -C "$ROOT" log -1 --format=%ct)}"
BUILT="$(date -u -d "@$EPOCH" +%Y-%m-%dT%H:%M:%SZ)"

mkdir -p "$OUT"
if [ -n "$(ls -A "$OUT")" ]; then
  echo "release.sh: $OUT is not empty" >&2
  exit 2
fi
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Each target is os/arch/arm, the last being the ARM version of a 32-bit ARM
# build and empty otherwise.
for target in linux/amd64/ linux/arm64/ linux/arm/7 darwin/amd64/ darwin/arm64/; do
  IFS=/ read -r os arch arm <<<"$target"
  name="docker-mobile-agent_${VERSION}_${os}_${arch}${arm:+v$arm}"
  stage="$WORK/$name"
  mkdir "$stage"
  # What the Go of the caller could add to a build, from its environment or
  # from what go env -w wrote, is taken away, so that the bytes depend on the
  # commit and the Go alone.
  (
    cd "$ROOT/agent"
    env -u GOFLAGS -u GOAMD64 -u GOARM64 -u GO386 -u GOEXPERIMENT -u GOFIPS140 \
      GOENV=off CGO_ENABLED=0 GOOS="$os" GOARCH="$arch" GOARM="$arm" \
      go build -trimpath -buildvcs=false \
        -ldflags "-s -w -X 'main.version=$VERSION' -X 'main.commit=$COMMIT' -X 'main.built=$BUILT'" \
        -o "$stage/docker-mobile-agent" ./cmd/agent
  )
  cp "$ROOT/LICENSE" "$stage/LICENSE"
  cp "$ROOT/agent/THIRD_PARTY_NOTICES" "$stage/THIRD_PARTY_NOTICES"
  cp "$ROOT/agent/README.md" "$stage/README.md"
  if [ "$os" = linux ]; then
    cp "$ROOT/agent/deploy/docker-mobile-agent.service" "$stage/docker-mobile-agent.service"
  fi
  # What the files are allowed to do is set here and not taken from the
  # checkout, which differs from one machine to the next.
  chmod 0755 "$stage" "$stage/docker-mobile-agent"
  find "$stage" -type f ! -name docker-mobile-agent -exec chmod 0644 {} +
  tar -C "$WORK" --format=ustar --sort=name --mtime="@$EPOCH" \
      --owner=0 --group=0 --numeric-owner -cf - "$name" \
    | gzip -n -9 > "$OUT/$name.tar.gz"
  echo "built $name.tar.gz"
done

( cd "$OUT" && sha256sum -- *.tar.gz > SHA256SUMS )
echo "wrote $OUT/SHA256SUMS"
