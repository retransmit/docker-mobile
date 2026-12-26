#!/usr/bin/env bash
# Gives an image that was pushed by its digest alone the names of a release:
# its version, and "latest" when that is asked for. It is the last step of a
# release, taken once everything else has worked, so that nobody pulls a
# version that is not finished.
#
# A version that names another image already is left as it is, and that is
# an error: a version that was released does not change.
#
# "latest" is moved only when the image it names now is not of a newer
# version, by the label org.opencontainers.image.version the image carries.
# That is asked here, at the moment the name is moved: a release that was
# started when it was the newest, and ends after a newer one, leaves "latest"
# where it is. A "latest" whose label is no version is left alone as well,
# and that is an error: nothing says whether it is older.
#
# Usage:   agent/scripts/release-tag.sh IMAGE DIGEST VERSION LATEST
#   IMAGE    as in ghcr.io/retransmit/docker-mobile-agent
#   DIGEST   as in sha256:0123...; the image must be in the registry under it
#   VERSION  as in 1.2.3
#   LATEST   true to move "latest" to this image as well
#
# Needs docker with buildx, logged in to the registry.
set -euo pipefail
export LC_ALL=C

IMAGE="${1:?usage: release-tag.sh IMAGE DIGEST VERSION LATEST}"
DIGEST="${2:?usage: release-tag.sh IMAGE DIGEST VERSION LATEST}"
VERSION="${3:?usage: release-tag.sh IMAGE DIGEST VERSION LATEST}"
LATEST="${4:?usage: release-tag.sh IMAGE DIGEST VERSION LATEST}"

if ! [[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "release-tag.sh: \"$DIGEST\" is not a digest" >&2
  exit 2
fi
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "release-tag.sh: the version \"$VERSION\" is not of the form 1.2.3 or 1.2.3-rc.1" >&2
  exit 2
fi
if [ "$LATEST" = "true" ] && [[ "$VERSION" == *-* ]]; then
  echo "release-tag.sh: $VERSION is a pre-release, and \"latest\" is never one" >&2
  exit 2
fi
ERR="$(mktemp)"
trap 'rm -f "$ERR"' EXIT

# inspect NAME FORMAT: what the registry says of NAME, in FORMAT. What it
# says on standard error is kept apart, in $ERR, so that a warning cannot be
# taken for the answer.
inspect() {
  docker buildx imagetools inspect "$1" --format "$2" 2>"$ERR"
}
# missing: whether the last inspect failed because the name is not there.
# Any other answer of the registry is not taken for "not there".
missing() {
  grep -qF 'not found' "$ERR"
}

if named="$(inspect "$IMAGE:$VERSION" '{{.Manifest.Digest}}')"; then
  if [ "$named" != "$DIGEST" ]; then
    echo "release-tag.sh: $IMAGE:$VERSION names another image already ($named), and is left as it is" >&2
    exit 1
  fi
  echo "$IMAGE:$VERSION names this image already"
elif missing; then
  docker buildx imagetools create --tag "$IMAGE:$VERSION" "$IMAGE@$DIGEST"
  echo "$IMAGE:$VERSION now names $DIGEST"
else
  echo "release-tag.sh: cannot find out whether $IMAGE:$VERSION is there: $(cat "$ERR")" >&2
  exit 1
fi

if [ "$LATEST" != "true" ]; then
  exit 0
fi
if current="$(inspect "$IMAGE:latest" '{{with index .Image "linux/amd64"}}{{index .Config.Labels "org.opencontainers.image.version"}}{{end}}')"; then
  if ! [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "release-tag.sh: $IMAGE:latest names an image whose version is \"$current\", which is not of the form 1.2.3, and is left as it is" >&2
    exit 1
  fi
  newest="$(printf '%s\n%s\n' "$current" "$VERSION" | sort -V | tail -n 1)"
  if [ "$current" != "$VERSION" ] && [ "$newest" = "$current" ]; then
    echo "$IMAGE:latest names $current, which is newer than $VERSION, and is left as it is"
    exit 0
  fi
elif ! missing; then
  echo "release-tag.sh: cannot find out what $IMAGE:latest names: $(cat "$ERR")" >&2
  exit 1
fi
docker buildx imagetools create --tag "$IMAGE:latest" "$IMAGE@$DIGEST"
echo "$IMAGE:latest now names $DIGEST"
