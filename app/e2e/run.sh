#!/usr/bin/env bash
# Runs the app's own code against an agent in a container, in front of the
# Docker daemon of this machine.
#
# Usage:   app/e2e/run.sh IMAGE
#   IMAGE  of the agent, for example one built with
#            docker build -f agent/Dockerfile -t docker-mobile-agent:test .
#
# Needs docker and flutter, and port 18473 on 127.0.0.1.
set -euo pipefail
IMAGE="${1:?usage: run.sh IMAGE}"
export E2E_CONTAINER="dma-e2e-$$" E2E_PORT=18473
trap 'docker rm -f -v "$E2E_CONTAINER" >/dev/null 2>&1 || true' EXIT
docker run -d --name "$E2E_CONTAINER" -p "127.0.0.1:$E2E_PORT:8443" \
  -v /var/run/docker.sock:/var/run/docker.sock "$IMAGE" >/dev/null
for _ in $(seq 1 30); do
  if docker exec "$E2E_CONTAINER" docker-mobile-agent healthcheck 2>/dev/null; then break; fi
  sleep 1
done
cd "$(dirname "$0")/.."
flutter test e2e/agent_e2e_test.dart
