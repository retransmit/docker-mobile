#!/usr/bin/env bash
# up IMAGE: a registry with versions of a small image, and an agent that takes
# a shared token. down: removes them and what the test left.
set -euo pipefail
REG="${E2E_REGISTRY:-localhost:18475}"
down() {
  docker ps -aq --filter name=dma-e2e- | xargs -r docker rm -f -v
  docker volume ls -q --filter name=dma-e2e- | xargs -r docker volume rm
  docker network ls -q --filter name=dma-e2e- | xargs -r docker network rm
  docker images -q "$REG/dma-e2e-app" | sort -u | xargs -r docker rmi -f
}
if [ "${1:-}" = down ]; then down; exit; fi
IMAGE="${2:?usage: update-setup.sh up IMAGE}"
down >/dev/null 2>&1 || true
docker run -d --name dma-e2e-registry -p "127.0.0.1:${REG##*:}:5000" registry:2 >/dev/null
docker run -d --name dma-e2e-agent -p "127.0.0.1:${E2E_PORT:-18474}:8080" -e AGENT_TOKEN="$E2E_TOKEN" \
  -v /var/run/docker.sock:/var/run/docker.sock "$IMAGE" --insecure-http >/dev/null
image() { # tag version command
  docker build -q -t "$REG/dma-e2e-app:$1" - >/dev/null <<DOCKERFILE
FROM busybox:1.37
ENV VERSION=$2 ONLY_$2=yes
LABEL dma.version=$2
EXPOSE 80
VOLUME /data
HEALTHCHECK --interval=1s --retries=1 CMD test ! -e /tmp/sick
ENTRYPOINT ["sh", "-c"]
CMD ["trap 'exit 0' TERM; echo version $2; $3; while :; do sleep 0.1; done"]
DOCKERFILE
  docker push -q "$REG/dma-e2e-app:$1" >/dev/null
}
image one 1 true
image two 2 true
image crash 3 'echo no luck today >&2; exit 3'
image sick 4 'touch /tmp/sick'
for _ in $(seq 1 30); do
  if docker exec dma-e2e-agent docker-mobile-agent healthcheck 2>/dev/null; then exit; fi
  sleep 1
done
docker logs dma-e2e-agent; exit 1
