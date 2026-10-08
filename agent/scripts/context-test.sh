#!/usr/bin/env bash
# Tests what a build of the image is sent. The ignore file of the repository
# is put on top of a made-up tree that holds what belongs into a build next
# to what must never leave the machine: a state folder with its key, a token
# file, the app, an old binary. What Docker is sent of it is listed, and must
# be exactly the part that belongs.
#
# Usage:   agent/scripts/context-test.sh
#
# Needs docker with buildx. Nothing is written outside a temporary folder.
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
T="$TMP/tree"

# put PATH...: makes each file, with its folders.
put() {
  local f
  for f in "$@"; do
    mkdir -p "$T/$(dirname "$f")"
    echo "$f" > "$T/$f"
  done
}
# What a build needs.
put LICENSE agent/go.mod agent/go.sum agent/Dockerfile agent/THIRD_PARTY_NOTICES \
    agent/cmd/agent/main.go agent/internal/state/dir.go \
    agent/internal/pairing/testdata/vectors.json agent/deploy/compose.yaml
# What stays here.
put agent/.agent-data/tls.key agent/.agent-data/devices.json \
    agent/cmd/agent/.agent-data/tls.key \
    agent/deploy/agent_token agent/agent_token agent_token \
    agent/internal/state/tls.key agent/internal/state/tls.crt agent/internal/state/devices.json \
    agent/internal/state/.tls.key.123456 agent/internal/state/.tls.crt.123456 \
    agent/internal/state/.devices.json.123456 \
    agent/.agent-data/admin.sock agent/internal/state/admin.sock agent/internal/state/agent.lock \
    agent/.env agent/cmd/agent/.env.production \
    agent/server.key agent/deploy/proxy.crt agent/deploy/proxy.cer agent/deploy/chain.pem \
    agent/deploy/store.p12 agent/deploy/store.pfx agent/upload.jks agent/debug.keystore \
    agent/deploy/registry.token agent/aws-credentials.json agent/deploy/secrets/password \
    agent/vendor/modules.txt agent/vendor/golang.org/x/sys/unix/zerrors_linux.go \
    agent/agent.exe agent/bin/docker-mobile-agent agent/dist/SHA256SUMS \
    app/lib/main.dart app/android/key.properties docs/notes.md \
    README.md SECURITY.md .github/workflows/ci.yml
cp "$ROOT/.dockerignore" "$T/.dockerignore"

want="LICENSE
agent
agent/Dockerfile
agent/THIRD_PARTY_NOTICES
agent/cmd
agent/cmd/agent
agent/cmd/agent/main.go
agent/deploy
agent/deploy/compose.yaml
agent/go.mod
agent/go.sum
agent/internal
agent/internal/pairing
agent/internal/pairing/testdata
agent/internal/pairing/testdata/vectors.json
agent/internal/state
agent/internal/state/dir.go"

# A build that does nothing but hand back what it was sent.
printf 'FROM scratch\nCOPY . /\n' \
  | docker buildx build -q -f - --output "type=tar,dest=$TMP/sent.tar" "$T" >/dev/null
got="$(tar -tf "$TMP/sent.tar" | sed 's#/$##' | sort)"

if [ "$got" = "$want" ]; then
  echo "ok    a build is sent the agent's source and the licence, and nothing else"
  echo "all checks passed"
  exit 0
fi
echo "FAIL  a build is sent the agent's source and the licence, and nothing else"
echo "what differs (< was sent and should not be, > should be sent and was not):"
diff <(echo "$got") <(echo "$want") || true
exit 1
