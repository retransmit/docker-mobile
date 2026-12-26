#!/usr/bin/env bash
# Tests an image of the agent against the Docker daemon of this machine: the
# layout of the image, the agent with its own certificate, the agent over
# plain HTTP with a shared token from a file, and the agent as another user
# than root. Everything it starts is named dma-test-<pid>-... and removed
# again at the end.
#
# Usage:   agent/scripts/image-test.sh IMAGE
#   IMAGE  the image to test, for example one built with
#            docker build -f agent/Dockerfile -t docker-mobile-agent:test .
#
# Environment:
#   DOCKER_SOCKET   socket of the daemon the agent is to control
#                   (default /var/run/docker.sock)
#   PORT_BASE       first of three ports on 127.0.0.1 the test uses
#                   (default 18443)
#   EXPECT_VERSION  what the build was told to stamp in, as VERSION, COMMIT
#   EXPECT_COMMIT   and BUILT. Each one that is set is looked for in what
#   EXPECT_BUILT    the version command prints and in the labels of the
#                   image; one that is not set is not checked.
#   EXPECT_GO       the Go the binary must be built with, as in go1.27.5
#
# Needs docker, curl and openssl.
set -euo pipefail

IMAGE="${1:?usage: image-test.sh IMAGE}"
SOCK="${DOCKER_SOCKET:-/var/run/docker.sock}"
PORT_TLS="${PORT_BASE:-18443}"
PORT_PLAIN=$((PORT_TLS + 1))
PORT_USER=$((PORT_TLS + 2))
P="dma-test-$$"
TMP="$(mktemp -d)"
FAILED=0

cleanup() {
  docker rm -f -v "$P-files" "$P-tls" "$P-plain" "$P-flag" "$P-user" "$P-refused" >/dev/null 2>&1 || true
  docker volume rm -f "$P-data" "$P-plain" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; FAILED=$((FAILED + 1)); }
# check DESCRIPTION COMMAND...: the command must succeed.
check() {
  local what="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$what"; else fail "$what"; fi
}
# has DESCRIPTION TEXT PATTERN: the text must contain the fixed string.
has() {
  if grep -qF -- "$3" <<<"$2"; then ok "$1"; else fail "$1 (missing: $3)"; fi
}
# lacks DESCRIPTION TEXT PATTERN: the text must not contain the fixed string.
lacks() {
  if grep -qF -- "$3" <<<"$2"; then fail "$1 (found: $3)"; else ok "$1"; fi
}
# keeps DESCRIPTION TEXT SECRET: the text must not contain the secret. What
# was found is not printed: it is the secret.
keeps() {
  if grep -qF -- "$3" <<<"$2"; then fail "$1"; else ok "$1"; fi
}
# healthy CONTAINER: waits until the health check of the image passes.
healthy() {
  local status
  for _ in $(seq 1 60); do
    status="$(docker inspect --format '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null || true)"
    case "$status" in
      running/healthy) return 0 ;;
      exited/*|dead/*|"") return 1 ;;
    esac
    sleep 1
  done
  return 1
}

echo "== the image"
config="$(docker image inspect "$IMAGE" --format 'user=[{{.Config.User}}] entrypoint={{json .Config.Entrypoint}} cmd={{json .Config.Cmd}} env={{json .Config.Env}} volumes={{json .Config.Volumes}} ports={{json .Config.ExposedPorts}} health={{json .Config.Healthcheck.Test}} licence={{index .Config.Labels "org.opencontainers.image.licenses"}}' 2>&1 || true)"
has "it runs as root unless told otherwise" "$config" 'user=[]'
has "it starts the agent" "$config" 'entrypoint=["/usr/local/bin/docker-mobile-agent"] cmd=["serve"]'
has "the state folder is /data" "$config" '"AGENT_DATA=/data"'
has "/data is a volume" "$config" 'volumes={"/data":{}}'
has "port 8443 is announced" "$config" '"8443/tcp"'
has "the health check is the agent's own command" "$config" 'health=["CMD","/usr/local/bin/docker-mobile-agent","healthcheck"]'
has "the licence is named" "$config" 'licence=GPL-3.0-only'
labels="$(docker image inspect "$IMAGE" --format 'version={{index .Config.Labels "org.opencontainers.image.version"}} revision={{index .Config.Labels "org.opencontainers.image.revision"}} created={{index .Config.Labels "org.opencontainers.image.created"}} source={{index .Config.Labels "org.opencontainers.image.source"}}' 2>&1 || true)"
has "it names the repository it is built from" "$labels" 'source=https://github.com/retransmit/docker-mobile'
# A container that is made and never started, to look at the files in it:
# each with its mode, its owner and its name.
docker create --name "$P-files" "$IMAGE" >/dev/null
files="$(docker export "$P-files" | tar -tvf - | sed 's/ -> .*$//' | awk '{print $1, $2, $NF}')"
docker rm -v "$P-files" >/dev/null
has "the binary is in place" "$files" '-rwxr-xr-x 0/0 usr/local/bin/docker-mobile-agent'
has "the state folder is root's own" "$files" 'drwx------ 0/0 data/'
has "the licence text is in the image" "$files" '-rw-r--r-- 0/0 usr/share/licenses/docker-mobile-agent/LICENSE'
has "and the notices of the software it is built from" "$files" '-rw-r--r-- 0/0 usr/share/licenses/docker-mobile-agent/THIRD_PARTY_NOTICES'
# What Docker itself puts into every container is taken out of the list.
# What is left is the image, and that is these ten entries and no other.
ours="$(grep -vxE '[^ ]+ [^ ]+ (\.dockerenv|dev/|dev/console|dev/pts/|dev/shm/|etc/|etc/hostname|etc/hosts|etc/mtab|etc/resolv\.conf|proc/|sys/)' <<<"$files" | LC_ALL=C sort -k3 || true)"
whole='drwx------ 0/0 data/
drwxr-xr-x 0/0 usr/
drwxr-xr-x 0/0 usr/local/
drwxr-xr-x 0/0 usr/local/bin/
-rwxr-xr-x 0/0 usr/local/bin/docker-mobile-agent
drwxr-xr-x 0/0 usr/share/
drwxr-xr-x 0/0 usr/share/licenses/
drwxr-xr-x 0/0 usr/share/licenses/docker-mobile-agent/
-rw-r--r-- 0/0 usr/share/licenses/docker-mobile-agent/LICENSE
-rw-r--r-- 0/0 usr/share/licenses/docker-mobile-agent/THIRD_PARTY_NOTICES'
if [ "$ours" = "$whole" ]; then
  ok "and that is all of the image: no shell, no source, every folder open to read"
else
  fail "and that is all of the image: no shell, no source, every folder open to read"
  echo "      what differs (< is in the image, > is what belongs there):"
  diff <(echo "$ours") <(echo "$whole") | sed 's/^/      /' || true
fi
version="$(docker run --rm "$IMAGE" version 2>&1 || true)"
form='^docker-mobile-agent [^ ]+ \(commit [^ ,]+, built [^ ,]+, go[0-9][^ ]*\)$'
if [[ "$version" =~ $form ]]; then ok "the version command says the version, the commit, the time and the Go"; else fail "the version command says the version, the commit, the time and the Go (got: $version)"; fi
# What the build was told to stamp in, where the caller says what that was.
if [ -n "${EXPECT_VERSION:-}" ]; then
  has "the version is the one stamped in" "$version" "docker-mobile-agent $EXPECT_VERSION ("
  has "and so is the label" "$labels" "version=$EXPECT_VERSION "
fi
if [ -n "${EXPECT_COMMIT:-}" ]; then
  has "the commit is the one stamped in" "$version" "(commit ${EXPECT_COMMIT:0:12}, "
  has "and so is the label" "$labels" "revision=$EXPECT_COMMIT "
fi
if [ -n "${EXPECT_BUILT:-}" ]; then
  has "the build time is the one stamped in" "$version" ", built $EXPECT_BUILT, "
  has "and so is the label" "$labels" "created=$EXPECT_BUILT "
fi
if [ -n "${EXPECT_GO:-}" ]; then
  has "it is built with the Go that was asked for" "$version" ", $EXPECT_GO)"
fi

echo "== with its own certificate, locked down"
docker run -d --name "$P-tls" \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  -p "127.0.0.1:$PORT_TLS:8443" \
  -v "$SOCK:/var/run/docker.sock" -v "$P-data:/data" \
  -e AGENT_ADVERTISE="agent.test:$PORT_TLS" -e AGENT_NAME="image test" \
  "$IMAGE" >/dev/null
check "the container becomes healthy" healthy "$P-tls"
shown="$(docker exec "$P-tls" docker-mobile-agent fingerprint || true)"
# The key the port presents, hashed the way curl wants it for pinning. A
# port that does not answer gives no key, and then nothing is hashed.
key="$(timeout 20 openssl s_client -connect "127.0.0.1:$PORT_TLS" </dev/null 2>/dev/null | openssl x509 -pubkey -noout 2>/dev/null || true)"
served=""
if [ -n "$key" ] && openssl pkey -pubin -outform DER -out "$TMP/key.der" <<<"$key" 2>/dev/null; then
  served="$(openssl dgst -sha256 -binary "$TMP/key.der" | openssl base64 -A)"
fi
pin="$(tr '+/' '-_' <<<"$served" | tr -d '=')"
if [ -n "$pin" ] && [ "$shown" = "SHA256:$pin" ]; then ok "the fingerprint command shows the key the port presents"; else fail "the fingerprint command shows the key the port presents (shown: $shown, served: $pin)"; fi
check "a client that pins that key gets an answer" \
  test "$(curl -sk --max-time 10 --pinnedpubkey "sha256//$served" "https://127.0.0.1:$PORT_TLS/healthz")" = "ok"
check "without a token the answer is 401" \
  test "$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' "https://127.0.0.1:$PORT_TLS/containers/json")" = "401"
has "no phone is paired at first" "$(docker exec "$P-tls" docker-mobile-agent devices 2>&1 || true)" 'No phone is paired'
pair="$(timeout 8 docker exec "$P-tls" docker-mobile-agent pair --no-qr 2>&1 || true)"
has "pair shows a code" "$pair" 'Code:'
has "pair shows the advertised address" "$pair" "Address:      agent.test:$PORT_TLS"
has "pair shows the fingerprint" "$pair" "Fingerprint:  $shown"
has "pair shows a link" "$pair" 'dockermobile://'
# The code as pair shows it, in groups, and as the link carries it, in one
# piece. Where no code was shown, the check above has said so.
code="$(sed -n 's/^ *Code: *//p' <<<"$pair" | head -1 || true)"
joined="${code//-/}"
log="$(docker logs "$P-tls" 2>&1 || true)"
keeps "the pairing code is not in the container's log" "$log" "${code:-no code was shown}"
keeps "and not the way the link carries it either" "$log" "${joined:-no code was shown}"
docker rm -f "$P-tls" >/dev/null
docker run -d --name "$P-tls" --read-only --cap-drop ALL --security-opt no-new-privileges \
  -v "$SOCK:/var/run/docker.sock" -v "$P-data:/data" "$IMAGE" >/dev/null
check "a new container on the same volume becomes healthy" healthy "$P-tls"
if [ "$(docker exec "$P-tls" docker-mobile-agent fingerprint || true)" = "$shown" ]; then ok "and it has the same key"; else fail "and it has the same key"; fi
started="$(date +%s)"
docker stop "$P-tls" >/dev/null
took=$(( $(date +%s) - started ))
status="$(docker inspect --format '{{.State.ExitCode}}' "$P-tls")"
if [ "$status" = "0" ] && [ "$took" -lt 9 ]; then ok "docker stop ends the agent cleanly"; else fail "docker stop ends the agent cleanly (exit $status after ${took}s)"; fi
lacks "nothing in its log is an error" "$(docker logs "$P-tls" 2>&1)" 'level=ERROR'

echo "== over plain HTTP, with the shared token in a file, against the daemon"
token="$(openssl rand -hex 24)"
printf '%s\n' "$token" > "$TMP/shared"
chmod 0644 "$TMP/shared"
docker run -d --name "$P-plain" \
  -p "127.0.0.1:$PORT_PLAIN:8080" \
  -v "$SOCK:/var/run/docker.sock" -v "$P-plain:/data" \
  -v "$TMP/shared:/run/secrets/agent_token:ro" \
  -e AGENT_INSECURE_HTTP=1 -e AGENT_TOKEN_FILE=/run/secrets/agent_token \
  "$IMAGE" >/dev/null
check "the container becomes healthy, so the health check follows the mode" healthy "$P-plain"
# api PATH: asks the daemon through the agent. A port that does not answer
# gives nothing, and the checks say so.
api() { curl -s --max-time 10 -H "Authorization: Bearer $token" "http://127.0.0.1:$PORT_PLAIN$1" || true; }
has "the daemon's version comes through" "$(api /version)" '"ApiVersion"'
has "the daemon's list of containers has the agent in it" "$(api '/containers/json?all=1')" "/$P-plain"
inspect="$(api "/containers/$P-plain/json")"
has "an inspect of the agent shows where the token is" "$inspect" 'AGENT_TOKEN_FILE=/run/secrets/agent_token'
keeps "and not the token" "$inspect" "$token"
has "the agent's own log comes through the daemon" "$(api "/containers/$P-plain/logs?stdout=1&stderr=1&tail=20" | tr -d '\000')" 'docker-mobile-agent started'
# A terminal: the daemon is asked to run the agent's version command in the
# agent's container, and the agent's WebSocket carries what it prints.
exec_id="$(curl -s --max-time 10 -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
  -d '{"AttachStdin":true,"AttachStdout":true,"AttachStderr":true,"Tty":true,"Cmd":["/usr/local/bin/docker-mobile-agent","version"]}' \
  "http://127.0.0.1:$PORT_PLAIN/containers/$P-plain/exec" | sed -n 's/.*"Id":"\([0-9a-f]*\)".*/\1/p' || true)"
terminal="$(curl -s -i -N --http1.1 --max-time 10 \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
  -H "Authorization: Bearer $token" "http://127.0.0.1:$PORT_PLAIN/exec/$exec_id/ws" | tr -d '\000' || true)"
has "a terminal opens through the agent" "$terminal" '101 Switching Protocols'
has "and carries what the command prints" "$terminal" "$version"
check "a wrong token is refused" \
  test "$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer wrong-wrong-wrong-wrong' "http://127.0.0.1:$PORT_PLAIN/version")" = "401"
check "a request from a web page is refused" \
  test "$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" -H 'Origin: https://example.com' "http://127.0.0.1:$PORT_PLAIN/version")" = "403"
keeps "the token is not in the container's log" "$(docker logs "$P-plain" 2>&1)" "$token"
# The same mode, asked for on the command line and not through the
# environment. Nothing tells the health check of this container: it has to
# ask the agent how it listens.
docker run -d --name "$P-flag" \
  -v "$TMP/shared:/run/secrets/agent_token:ro" -e AGENT_TOKEN_FILE=/run/secrets/agent_token \
  "$IMAGE" --insecure-http >/dev/null
check "plain HTTP asked for on the command line is healthy as well" healthy "$P-flag"

echo "== as another user than root"
docker run -d --name "$P-user" \
  --user 10001:10001 --group-add "$(stat -c %g "$SOCK")" \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /data:uid=10001,gid=10001,mode=0700 \
  -p "127.0.0.1:$PORT_USER:8080" \
  -v "$SOCK:/var/run/docker.sock" \
  -v "$TMP/shared:/run/secrets/agent_token:ro" \
  -e AGENT_INSECURE_HTTP=1 -e AGENT_TOKEN_FILE=/run/secrets/agent_token \
  "$IMAGE" >/dev/null
check "the container becomes healthy" healthy "$P-user"
has "the daemon answers through the socket's group" \
  "$(curl -s --max-time 10 -H "Authorization: Bearer $token" "http://127.0.0.1:$PORT_USER/version" || true)" '"ApiVersion"'
# An agent that did not refuse would go on serving: it gets half a minute.
refused="$(timeout 30 docker run --name "$P-refused" --user 10001:10001 -v "$P-data:/data" "$IMAGE" 2>&1 || true)"
has "a state folder of another user is refused in one clear line" "$refused" 'state folder /data belongs to another user (uid 0, and the agent runs as uid 10001)'
check "and that line is all the agent says" test "$(grep -c '' <<<"$refused")" = "1"
if [ "$(docker inspect --format '{{.State.ExitCode}}' "$P-refused" 2>/dev/null || true)" = "1" ]; then ok "and the agent ends with status 1"; else fail "and the agent ends with status 1"; fi

echo
if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED check(s) failed. Logs of the containers:"
  for c in "$P-tls" "$P-plain" "$P-flag" "$P-user"; do
    echo "--- $c"; docker logs "$c" 2>&1 | tail -20 || true
  done
  exit 1
fi
echo "all checks passed"
