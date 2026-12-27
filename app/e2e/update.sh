#!/usr/bin/env bash
# Updates real containers with the app's own code, through an agent, on the
# Docker daemon of this machine: good updates, bad ones, and cut off ones.
# Everything it makes is called dma-e2e-..., and is removed again.
#
# Usage:   app/e2e/update.sh IMAGE
#   IMAGE  of the agent, see run.sh
#
# Needs docker and flutter, and the ports 18474 to 18476 on 127.0.0.1.
set -euo pipefail
IMAGE="${1:?usage: update.sh IMAGE}"
HERE="$(cd "$(dirname "$0")" && pwd)"
export E2E_PORT=18474 E2E_REGISTRY=localhost:18475 E2E_TOKEN="e2e-token-of-more-than-sixteen"
trap '"$HERE/update-setup.sh" down >/dev/null 2>&1 || true' EXIT
"$HERE/update-setup.sh" up "$IMAGE"
cd "$HERE/.."
flutter test e2e/update_e2e_test.dart
