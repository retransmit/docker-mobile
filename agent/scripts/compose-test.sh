#!/usr/bin/env bash
# Tests the two compose files in agent/deploy with an image of the agent,
# against the Docker daemon of this machine. The files are used as they are.
# An override that the test writes replaces only what would collide with a
# real agent on this machine: the image, the published port and the name of
# the volume. It works on copies in a temporary folder, in projects named
# dma-test-<pid>-..., and removes everything again at the end.
#
# Usage:   agent/scripts/compose-test.sh IMAGE
#
# Environment:
#   DOCKER_SOCKET  socket of the daemon the agent is to control
#                  (default /var/run/docker.sock)
#   PORT_BASE      first of two ports on 127.0.0.1 the test uses
#                  (default 18453)
#
# Needs docker with the compose plugin, curl and openssl. Run as another
# user than root it needs sudo once, to give the token file to root.
set -euo pipefail

IMAGE="${1:?usage: compose-test.sh IMAGE}"
SOCK="${DOCKER_SOCKET:-/var/run/docker.sock}"
PORT_TLS="${PORT_BASE:-18453}"
PORT_PLAIN=$((PORT_TLS + 1))
DEPLOY="$(cd "$(dirname "$0")/../deploy" && pwd)"
P="dma-test-$$"
TMP="$(mktemp -d)"
FAILED=0

cleanup() {
  docker compose -p "$P-tls" down -v --remove-orphans >/dev/null 2>&1 || true
  docker compose -p "$P-plain" down -v --remove-orphans >/dev/null 2>&1 || true
  docker volume rm -f "$P-tls-data" "$P-plain-data" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; FAILED=$((FAILED + 1)); }
check() {
  local what="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$what"; else fail "$what"; fi
}
has() {
  if grep -qF -- "$3" <<<"$2"; then ok "$1"; else fail "$1 (missing: $3)"; fi
}
lacks() {
  if grep -qF -- "$3" <<<"$2"; then fail "$1 (found: $3)"; else ok "$1"; fi
}

cp "$DEPLOY/compose.yaml" "$DEPLOY/compose.plain-http.yaml" "$TMP/"
# override FILE PORT_ON_HOST PORT_IN_CONTAINER VOLUME: the image under test,
# one port on this machine only, the socket of the daemon to control, and a
# volume of the test's own in place of the agent's.
override() {
  cat > "$1" <<EOF
services:
  agent:
    image: $IMAGE
    ports: !override
      - "127.0.0.1:$2:$3"
    volumes: !override
      - $SOCK:/var/run/docker.sock
      - data:/data
volumes:
  data:
    name: $4
EOF
}
# settings CONTAINER: how the container is locked down, and where its state is.
settings() {
  docker inspect --format 'readonly={{.HostConfig.ReadonlyRootfs}} capdrop={{json .HostConfig.CapDrop}} secopt={{json .HostConfig.SecurityOpt}} restart={{.HostConfig.RestartPolicy.Name}} log={{.HostConfig.LogConfig.Type}}/{{index .HostConfig.LogConfig.Config "max-size"}}/{{index .HostConfig.LogConfig.Config "max-file"}} state={{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}' "$1" 2>&1 || true
}
locked='readonly=true capdrop=["ALL"] secopt=["no-new-privileges:true"] restart=unless-stopped'

echo "== compose.yaml"
override "$TMP/tls.override.yaml" "$PORT_TLS" 8443 "$P-tls-data"
tls=(docker compose -p "$P-tls" -f "$TMP/compose.yaml" -f "$TMP/tls.override.yaml")
shipped="$(docker compose -f "$DEPLOY/compose.yaml" config 2>&1 || true)"
has "the file as it is shipped is valid, and names the agent's volume" "$shipped" 'name: docker-mobile-agent'
check "the agent comes up healthy" "${tls[@]}" up -d --wait --wait-timeout 90
has "no phone is paired at first" "$("${tls[@]}" exec -T agent docker-mobile-agent devices 2>&1 || true)" 'No phone is paired'
has "the fingerprint command answers" "$("${tls[@]}" exec -T agent docker-mobile-agent fingerprint 2>&1 || true)" 'SHA256:'
check "the port answers over TLS" \
  test "$(curl -sk --max-time 10 "https://127.0.0.1:$PORT_TLS/healthz")" = "ok"
is="$(settings "$("${tls[@]}" ps -q agent)")"
has "the container is locked down as the file says" "$is" "$locked"
has "and its log is kept within bounds" "$is" 'log=json-file/10m/3'
has "the test keeps its state in a volume of its own" "$is" "state=$P-tls-data"

echo "== compose.plain-http.yaml"
override "$TMP/plain.override.yaml" "$PORT_PLAIN" 8080 "$P-plain-data"
# The token as the guide says to keep it: root's, and closed to everyone
# else. The container has none of root's privileges, and still has to read it.
token="$(openssl rand -hex 24)"
( umask 077; printf '%s\n' "$token" > "$TMP/agent_token" )
if [ "$(id -u)" != "0" ]; then
  sudo -n chown 0:0 "$TMP/agent_token"
fi
plain=(docker compose -p "$P-plain" -f "$TMP/compose.plain-http.yaml" -f "$TMP/plain.override.yaml")
shipped="$(docker compose -f "$TMP/compose.plain-http.yaml" config 2>&1 || true)"
has "the file as it is shipped is valid, and names the agent's volume" "$shipped" 'name: docker-mobile-agent'
has "the token file is root's alone" "$(stat -c '%a %u' "$TMP/agent_token")" '600 0'
check "the agent comes up healthy" "${plain[@]}" up -d --wait --wait-timeout 90
has "the daemon's version comes through with the token from the file" \
  "$(curl -s --max-time 10 -H "Authorization: Bearer $token" "http://127.0.0.1:$PORT_PLAIN/version")" '"ApiVersion"'
check "without the token the answer is 401" \
  test "$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT_PLAIN/version")" = "401"
inspect="$(docker inspect "$("${plain[@]}" ps -q agent)" 2>&1 || true)"
has "an inspect of the agent shows where the token is" "$inspect" 'AGENT_TOKEN_FILE=/run/secrets/agent_token'
lacks "and not the token" "$inspect" "$token"
is="$(settings "$("${plain[@]}" ps -q agent)")"
has "the container is locked down as the file says" "$is" "$locked"
has "and its log is kept within bounds" "$is" 'log=json-file/10m/3'
has "the test keeps its state in a volume of its own" "$is" "state=$P-plain-data"

echo
if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED check(s) failed. Logs of the agents:"
  "${tls[@]}" logs --tail 20 2>&1 || true
  "${plain[@]}" logs --tail 20 2>&1 || true
  exit 1
fi
echo "all checks passed"
