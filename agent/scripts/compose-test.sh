#!/usr/bin/env bash
# Tests the two compose files in agent/deploy with an image of the agent,
# against the Docker daemon of this machine. The files are used as they are,
# with their own mounts. An override that the test writes replaces only what
# would collide with a real agent on this machine: the image, the published
# port and the name of the volume. What it replaces is read from the files
# themselves and checked there. It works on copies in a temporary folder, in
# projects named dma-test-<pid>-..., and removes everything again at the end.
#
# Usage:   agent/scripts/compose-test.sh IMAGE
#
# Environment:
#   PORT_BASE      first of two ports on 127.0.0.1 the test uses
#                  (default 18453)
#
# Needs docker with the compose plugin, curl and openssl, and the daemon's
# socket where the files expect it, at /var/run/docker.sock. Run as another
# user than root it needs sudo once, to give the token file to root.
set -euo pipefail

IMAGE="${1:?usage: compose-test.sh IMAGE}"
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
# keeps DESCRIPTION TEXT SECRET: the text must not contain the secret. What
# was found is not printed: it is the secret.
keeps() {
  if grep -qF -- "$3" <<<"$2"; then fail "$1"; else ok "$1"; fi
}

cp "$DEPLOY/compose.yaml" "$DEPLOY/compose.plain-http.yaml" "$TMP/"
# shipped FILE: what Compose makes of a file as it is shipped, one setting
# to a line, without indentation, list dashes and quotes. The project has a
# name of the test's own, so that the agent's name in it is the file's.
shipped() {
  docker compose -p "$P-shipped" -f "$DEPLOY/$1" config 2>&1 | sed 's/^[ -]*//; s/"//g' || true
}
# names TEXT LINE...: every LINE is a whole line of TEXT.
names() {
  local text="$1" line; shift
  for line in "$@"; do
    grep -qxF -- "$line" <<<"$text" || return 1
  done
}
# override FILE PORT_ON_HOST PORT_IN_CONTAINER VOLUME: the image under test,
# one port on this machine only, and a volume of the test's own in place of
# the agent's. The mounts stay the ones of the shipped file.
override() {
  cat > "$1" <<EOF
services:
  agent:
    image: $IMAGE
    ports: !override
      - "127.0.0.1:$2:$3"
volumes:
  data:
    name: $4
EOF
}
# settings CONTAINER: how the container is locked down, where its state is,
# and which socket it was given.
settings() {
  docker inspect --format 'readonly={{.HostConfig.ReadonlyRootfs}} capdrop={{json .HostConfig.CapDrop}} secopt={{json .HostConfig.SecurityOpt}} restart={{.HostConfig.RestartPolicy.Name}} log={{.HostConfig.LogConfig.Type}}/{{index .HostConfig.LogConfig.Config "max-size"}}/{{index .HostConfig.LogConfig.Config "max-file"}} state={{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}} socket={{range .Mounts}}{{if eq .Destination "/var/run/docker.sock"}}{{.Source}}{{end}}{{end}} end' "$1" 2>&1 || true
}
locked='readonly=true capdrop=["ALL"] secopt=["no-new-privileges:true"] restart=unless-stopped'

echo "== compose.yaml"
cfg="$(shipped compose.yaml)"
check "the file as it is shipped is valid, and names the agent's volume" names "$cfg" 'name: docker-mobile-agent'
check "and the image that is released" names "$cfg" 'image: ghcr.io/retransmit/docker-mobile-agent:latest'
check "it mounts that volume where the agent keeps its state" names "$cfg" 'source: data' 'target: /data'
check "it mounts the Docker socket of the machine where the agent looks for it" names "$cfg" 'source: /var/run/docker.sock' 'target: /var/run/docker.sock'
check "it publishes the port the agent serves TLS on" names "$cfg" 'published: 8443' 'target: 8443'
override "$TMP/tls.override.yaml" "$PORT_TLS" 8443 "$P-tls-data"
tls=(docker compose -p "$P-tls" -f "$TMP/compose.yaml" -f "$TMP/tls.override.yaml")
check "the agent comes up healthy" "${tls[@]}" up -d --wait --wait-timeout 90
has "no phone is paired at first" "$("${tls[@]}" exec -T agent docker-mobile-agent devices 2>&1 || true)" 'No phone is paired'
has "the fingerprint command answers" "$("${tls[@]}" exec -T agent docker-mobile-agent fingerprint 2>&1 || true)" 'SHA256:'
check "the port answers over TLS" \
  test "$(curl -sk --max-time 10 "https://127.0.0.1:$PORT_TLS/healthz")" = "ok"
is="$(settings "$("${tls[@]}" ps -q agent)")"
has "the container is locked down as the file says" "$is" "$locked"
has "and its log is kept within bounds" "$is" 'log=json-file/10m/3'
has "its state is in the volume, which for the test is one of its own" "$is" "state=$P-tls-data "
has "and it was given the Docker socket of the machine" "$is" 'socket=/var/run/docker.sock end'

echo "== compose.plain-http.yaml"
cfg="$(shipped compose.plain-http.yaml)"
check "the file as it is shipped is valid, and names the agent's volume" names "$cfg" 'name: docker-mobile-agent'
check "and the image that is released" names "$cfg" 'image: ghcr.io/retransmit/docker-mobile-agent:latest'
check "it mounts that volume where the agent keeps its state" names "$cfg" 'source: data' 'target: /data'
check "it mounts the Docker socket of the machine where the agent looks for it" names "$cfg" 'source: /var/run/docker.sock' 'target: /var/run/docker.sock'
check "it publishes the port the agent serves plain HTTP on" names "$cfg" 'published: 8080' 'target: 8080'
override "$TMP/plain.override.yaml" "$PORT_PLAIN" 8080 "$P-plain-data"
# The token as the guide says to keep it: root's, and closed to everyone
# else. The container has none of root's privileges, and still has to read it.
token="$(openssl rand -hex 24)"
( umask 077; printf '%s\n' "$token" > "$TMP/agent_token" )
if [ "$(id -u)" != "0" ]; then
  sudo -n chown 0:0 "$TMP/agent_token"
fi
plain=(docker compose -p "$P-plain" -f "$TMP/compose.plain-http.yaml" -f "$TMP/plain.override.yaml")
has "the token file is root's alone" "$(stat -c '%a %u' "$TMP/agent_token")" '600 0'
check "the agent comes up healthy" "${plain[@]}" up -d --wait --wait-timeout 90
has "the daemon's version comes through with the token from the file" \
  "$(curl -s --max-time 10 -H "Authorization: Bearer $token" "http://127.0.0.1:$PORT_PLAIN/version")" '"ApiVersion"'
check "without the token the answer is 401" \
  test "$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT_PLAIN/version")" = "401"
inspect="$(docker inspect "$("${plain[@]}" ps -q agent)" 2>&1 || true)"
has "an inspect of the agent shows where the token is" "$inspect" 'AGENT_TOKEN_FILE=/run/secrets/agent_token'
keeps "and not the token" "$inspect" "$token"
is="$(settings "$("${plain[@]}" ps -q agent)")"
has "the container is locked down as the file says" "$is" "$locked"
has "and its log is kept within bounds" "$is" 'log=json-file/10m/3'
has "its state is in the volume, which for the test is one of its own" "$is" "state=$P-plain-data "
has "and it was given the Docker socket of the machine" "$is" 'socket=/var/run/docker.sock end'

echo
if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED check(s) failed. Logs of the agents:"
  "${tls[@]}" logs --tail 20 2>&1 || true
  "${plain[@]}" logs --tail 20 2>&1 || true
  exit 1
fi
echo "all checks passed"
