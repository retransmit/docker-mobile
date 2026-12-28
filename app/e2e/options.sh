#!/usr/bin/env bash
# Changes networks, limits and files of real containers with the app's own
# code, through an agent, on the Docker daemon of this machine. Everything it
# makes is called dma-e2e-..., and is removed again.
#
# Usage:   app/e2e/options.sh IMAGE
#   IMAGE  of the agent, see run.sh
#
# Needs docker and flutter, and the ports 18474 and 18475 on 127.0.0.1.
set -euo pipefail
IMAGE="${1:?usage: options.sh IMAGE}"
HERE="$(cd "$(dirname "$0")" && pwd)"
export E2E_PORT=18474 E2E_REGISTRY=localhost:18475 E2E_TOKEN="e2e-token-of-more-than-sixteen" E2E_AGENT_IMAGE="$IMAGE"
trap '"$HERE/update-setup.sh" down >/dev/null 2>&1 || true' EXIT
"$HERE/update-setup.sh" up "$IMAGE"
cd "$HERE/.."
flutter test e2e/options_e2e_test.dart
