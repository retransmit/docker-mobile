#!/usr/bin/env bash
# Gives an image that was pushed by its digest alone the names of a release:
# its version, and "latest" when that is asked for. It is the last step of a
# release, taken once everything else has worked, so that nobody pulls a
# version that is not finished.
#
# A version that names another image already is left as it is, and that is
# an error: a version that was released does not change.
#
# Usage:   agent/scripts/release-tag.sh IMAGE DIGEST VERSION LATEST
#   IMAGE    as in ghcr.io/retransmit/docker-mobile-agent
#   DIGEST   as in sha256:0123...; the image must be in the registry under it
#   VERSION  as in 1.2.3
#   LATEST   true to move "latest" to this image as well
#
# Needs docker with buildx, logged in to the registry.
set -euo pipefail

IMAGE="${1:?usage: release-tag.sh IMAGE DIGEST VERSION LATEST}"
DIGEST="${2:?usage: release-tag.sh IMAGE DIGEST VERSION LATEST}"
VERSION="${3:?usage: release-tag.sh IMAGE DIGEST VERSION LATEST}"
LATEST="${4:?usage: release-tag.sh IMAGE DIGEST VERSION LATEST}"

if ! [[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "release-tag.sh: \"$DIGEST\" is not a digest" >&2
  exit 2
fi

if named="$(docker buildx imagetools inspect "$IMAGE:$VERSION" --format '{{.Manifest.Digest}}' 2>&1)"; then
  if [ "$named" != "$DIGEST" ]; then
    echo "release-tag.sh: $IMAGE:$VERSION names another image already ($named), and is left as it is" >&2
    exit 1
  fi
  echo "$IMAGE:$VERSION names this image already"
else
  # Only a version that is not there may be given. Any other answer of the
  # registry is not taken for "not there".
  case "$named" in
    *"not found"*) ;;
    *)
      echo "release-tag.sh: cannot find out whether $IMAGE:$VERSION is there: $named" >&2
      exit 1
      ;;
  esac
  docker buildx imagetools create --tag "$IMAGE:$VERSION" "$IMAGE@$DIGEST"
  echo "$IMAGE:$VERSION now names $DIGEST"
fi

if [ "$LATEST" = "true" ]; then
  docker buildx imagetools create --tag "$IMAGE:latest" "$IMAGE@$DIGEST"
  echo "$IMAGE:latest now names $DIGEST"
fi
