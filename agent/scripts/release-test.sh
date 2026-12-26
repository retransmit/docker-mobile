#!/usr/bin/env bash
# Tests agent/scripts/release.sh, release-info.sh and release-tag.sh: builds a
# release twice, with a version, a commit and a time of its own, looks at
# what came out, asks what a number of tags would release, and gives images
# their names in a registry that is made up. Nothing is written outside a
# temporary folder, and no registry is asked.
#
# Usage:   agent/scripts/release-test.sh
#
# Needs what release.sh needs. It runs the linux_amd64 binary, so it needs
# Linux on that architecture.
set -euo pipefail
# Names sort and times read the same way whatever the language and the time
# zone of the machine.
export LC_ALL=C TZ=UTC

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RELEASE="$ROOT/agent/scripts/release.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILED=0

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

VERSION=9.8.7-test.1
export COMMIT=0123456789abcdef0123456789abcdef01234567
export SOURCE_DATE_EPOCH=1759900000 # 2025-10-08T05:06:40Z
PREFIX="docker-mobile-agent_${VERSION}"

echo "== what is refused"
refused="$("$RELEASE" v1.2.3 "$TMP/refused" 2>&1 || true)"
has "a version with a v in front" "$refused" 'is not of the form 1.2.3'
check "and nothing was made for it" test ! -e "$TMP/refused"
mkdir "$TMP/taken" && touch "$TMP/taken/something"
has "a folder that holds something" "$("$RELEASE" 1.2.3 "$TMP/taken" 2>&1 || true)" 'is not empty'

echo "== a release, built twice"
"$RELEASE" "$VERSION" "$TMP/one" >/dev/null
# The second build starts with an empty cache of its own, so that it is built
# again and not taken from what the first left. And it is given settings of
# Go that would change the binary, which the script must not pass on.
echo GOARM64=v9.0 > "$TMP/goenv"
GOCACHE="$TMP/cache" GOENV="$TMP/goenv" GOFLAGS=-gcflags=all=-l GOAMD64=v3 "$RELEASE" "$VERSION" "$TMP/two" >/dev/null
want="SHA256SUMS
${PREFIX}_darwin_amd64.tar.gz
${PREFIX}_darwin_arm64.tar.gz
${PREFIX}_linux_amd64.tar.gz
${PREFIX}_linux_arm64.tar.gz
${PREFIX}_linux_armv7.tar.gz"
got="$(cd "$TMP/one" && printf '%s\n' *)"
if [ "$got" = "$want" ]; then ok "five archives and the checksums, and nothing else"; else fail "five archives and the checksums, and nothing else (got: ${got//$'\n'/ })"; fi
check "the checksums match the archives" bash -c "cd '$TMP/one' && sha256sum -c --strict SHA256SUMS"
check "the checksums name every archive" test "$(wc -l < "$TMP/one/SHA256SUMS")" = "5"
check "the second build is the first, byte for byte" diff -r "$TMP/one" "$TMP/two"

echo "== the archive for Linux on amd64"
listing="$(tar -tvzf "$TMP/one/${PREFIX}_linux_amd64.tar.gz" | awk '{print $1, $2, $4, $5, $6}')"
expect="drwxr-xr-x 0/0 2025-10-08 05:06 ${PREFIX}_linux_amd64/
-rw-r--r-- 0/0 2025-10-08 05:06 ${PREFIX}_linux_amd64/LICENSE
-rw-r--r-- 0/0 2025-10-08 05:06 ${PREFIX}_linux_amd64/README.md
-rw-r--r-- 0/0 2025-10-08 05:06 ${PREFIX}_linux_amd64/THIRD_PARTY_NOTICES
-rwxr-xr-x 0/0 2025-10-08 05:06 ${PREFIX}_linux_amd64/docker-mobile-agent
-rw-r--r-- 0/0 2025-10-08 05:06 ${PREFIX}_linux_amd64/docker-mobile-agent.service"
if [ "$listing" = "$expect" ]; then ok "its files, their modes, owner and time"; else fail "its files, their modes, owner and time:"; echo "$listing"; fi
tar -xzf "$TMP/one/${PREFIX}_linux_amd64.tar.gz" -C "$TMP"
dir="$TMP/${PREFIX}_linux_amd64"
bin="$dir/docker-mobile-agent"
line="$("$bin" version)"
has "the binary says what was stamped in" "$line" "docker-mobile-agent $VERSION (commit 0123456789ab, built 2025-10-08T05:06:40Z, go"
check "the licence in it is the repository's" cmp "$dir/LICENSE" "$ROOT/LICENSE"
check "the notices in it are the agent's" cmp "$dir/THIRD_PARTY_NOTICES" "$ROOT/agent/THIRD_PARTY_NOTICES"
check "the guide in it is the agent's" cmp "$dir/README.md" "$ROOT/agent/README.md"
check "the unit in it is the one in deploy" cmp "$dir/docker-mobile-agent.service" "$ROOT/agent/deploy/docker-mobile-agent.service"
info="$(go version -m "$bin")"
has "it is built without cgo" "$info" 'CGO_ENABLED=0'
has "and without the paths of the machine" "$info" '-trimpath=true'
lacks "nothing of the checkout's state is in it" "$info" 'vcs.'
# ldd fails for a binary that needs no library, and says why.
has "it is static" "$(ldd "$bin" 2>&1 || true)" 'not a dynamic executable'
# Every module the binary is built from has its notice, and so has Go. The
# modules are the ones the binary says it holds, and there are some.
modules="$(awk '$1 == "dep" {print $2}' <<<"$info")"
check "the binary names the modules it is built from" test -n "$modules"
for module in $modules "Go, the language"; do
  has "the notices name $module" "$(cat "$ROOT/agent/THIRD_PARTY_NOTICES")" "$module"
done

echo "== the other archives"
for target in linux_arm64:linux:arm64 linux_armv7:linux:arm darwin_amd64:darwin:amd64 darwin_arm64:darwin:arm64; do
  IFS=: read -r name os arch <<<"$target"
  tar -xzf "$TMP/one/${PREFIX}_${name}.tar.gz" -C "$TMP"
  info="$(go version -m "$TMP/${PREFIX}_${name}/docker-mobile-agent")"
  if grep -q "GOOS=$os\$" <<<"$info" && grep -q "GOARCH=$arch\$" <<<"$info"; then ok "$name is built for $os on $arch"; else fail "$name is built for $os on $arch"; fi
  check "$name holds the notices" test -f "$TMP/${PREFIX}_${name}/THIRD_PARTY_NOTICES"
done
has "the one for 32-bit ARM is for version 7 of it" "$(go version -m "$TMP/${PREFIX}_linux_armv7/docker-mobile-agent")" 'GOARM=7'
check "the unit goes with Linux" test -f "$TMP/${PREFIX}_linux_armv7/docker-mobile-agent.service"
check "and not with macOS" test ! -e "$TMP/${PREFIX}_darwin_arm64/docker-mobile-agent.service"

echo "== what a tag releases"
# A repository of its own, in which origin/main has one commit at first.
repo="$TMP/repo"
mkdir -p "$repo/agent/scripts"
cp "$ROOT/agent/scripts/release-info.sh" "$ROOT/agent/scripts/release.sh" "$repo/agent/scripts/"
printf 'ARG GO_VERSION=1.99.7\nFROM scratch\n' > "$repo/agent/Dockerfile"
g() { git -C "$repo" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false "$@"; }
g init -q -b main
g add .
GIT_AUTHOR_DATE=2025-10-08T05:06:40Z GIT_COMMITTER_DATE=2025-10-08T05:06:40Z g commit -q -m first
g update-ref refs/remotes/origin/main HEAD
first="$(g rev-parse HEAD)"
info="$repo/agent/scripts/release-info.sh"
# says TAG NAME: the value release-info.sh prints under NAME for TAG.
says() { "$info" "$1" 2>/dev/null | sed -n "s/^$2=//p"; }
expect="version=1.2.3
prerelease=false
latest=true
commit=$first
built=2025-10-08T05:06:40Z
go=1.99.7"
g tag agent/v1.2.3
if [ "$("$info" agent/v1.2.3 2>&1)" = "$expect" ]; then ok "a first release: its version, commit, time and Go, and it is the latest"; else fail "a first release: its version, commit, time and Go, and it is the latest (got: $("$info" agent/v1.2.3 2>&1 | tr '\n' ' '))"; fi
for tag in v1.2.3 agent/1.2.3 agent/v1.2 agent/v1.2.3.4 agent/v1.2.3- agent/vx.y.z "agent/v1.2.3 " agent/v; do
  out="$("$info" "$tag" 2>&1 || true)"
  if grep -qF 'is not of the form' <<<"$out" && ! grep -q '^version=' <<<"$out"; then ok "the tag \"$tag\" is refused"; else fail "the tag \"$tag\" is refused (got: $out)"; fi
done
check "a refused tag ends with an error" bash -c "! '$info' v1.2.3"

# A tag that names another commit than the one checked out is refused: what
# is built would not be what the tag says. Such a commit is made here next
# to main, without checking it out. A tag of it does not count for which
# release is the latest either, however new it is.
side="$(g commit-tree "HEAD^{tree}" -p HEAD -m side)"
g tag agent/v9.0.0 "$side"
out="$("$info" agent/v9.0.0 2>&1 || true)"
if grep -qF 'does not name the commit that is checked out' <<<"$out" && ! grep -q '^version=' <<<"$out"; then ok "a tag of another commit is refused"; else fail "a tag of another commit is refused (got: $out)"; fi
out="$("$info" agent/v9.0.1 2>&1 || true)"
if grep -qF 'does not name the commit that is checked out' <<<"$out" && ! grep -q '^version=' <<<"$out"; then ok "and so is a tag that is not there"; else fail "and so is a tag that is not there (got: $out)"; fi

# Which release is the latest: the newest version without a suffix among the
# tags that are on main, by the order of versions and not of letters. Every
# tag asked about names the commit that is checked out.
g tag agent/v1.10.0
g tag agent/v2.0.0-rc.1
g tag agent/v1.9.9
check "a version with a suffix is a pre-release" test "$(says agent/v2.0.0-rc.1 prerelease)" = "true"
check "it keeps its suffix" test "$(says agent/v2.0.0-rc.1 version)" = "2.0.0-rc.1"
check "and never is the latest" test "$(says agent/v2.0.0-rc.1 latest)" = "false"
check "the newest release is the latest, a newer tag next to main counting for nothing" test "$(says agent/v1.10.0 latest)" = "true"
check "an older one that is released again is not" test "$(says agent/v1.2.3 latest)" = "false"
check "a fix for an older version is not either" test "$(says agent/v1.9.9 latest)" = "false"
g tag agent/v2.0.0
check "a release after a release candidate of it is" test "$(says agent/v2.0.0 latest)" = "true"

echo more >> "$repo/agent/Dockerfile"
has "release.sh refuses a checkout with changes that are not committed" \
  "$(env -u COMMIT -u SOURCE_DATE_EPOCH "$repo/agent/scripts/release.sh" 1.2.3 "$TMP/dirty" 2>&1 || true)" 'changes that are not committed'
check "and makes nothing for it" test ! -e "$TMP/dirty"
g commit -q -a -m second
out="$("$info" agent/v1.2.3 2>&1 || true)"
if grep -qF 'is not on origin/main' <<<"$out" && ! grep -q '^version=' <<<"$out"; then ok "a commit that main does not have is refused"; else fail "a commit that main does not have is refused (got: $out)"; fi
g update-ref refs/remotes/origin/main HEAD
printf 'FROM scratch\n' > "$repo/agent/Dockerfile"
g commit -q -a -m third
g update-ref refs/remotes/origin/main HEAD
has "a Dockerfile that names no Go is refused" "$("$info" agent/v1.2.3 2>&1 || true)" 'names no Go version'

echo "== the names of the image"
# release-tag.sh against a registry made of files, behind a docker of its
# own on PATH: tag-NAME holds the digest a name has, label-DIGEST the
# version an image says it is, and broken makes every question fail.
export FAKE="$TMP/registry"
mkdir -p "$FAKE" "$TMP/bin"
cat > "$TMP/bin/docker" <<'END'
#!/usr/bin/env bash
set -eu
[ "$1 $2" = "buildx imagetools" ]
case "$3" in
  inspect) # NAME --format FORMAT
    if [ -e "$FAKE/broken" ]; then echo "ERROR: connection refused" >&2; exit 1; fi
    if [ ! -e "$FAKE/tag-${4##*:}" ]; then echo "ERROR: $4: not found" >&2; exit 1; fi
    digest="$(cat "$FAKE/tag-${4##*:}")"
    echo "WARNING: a warning is not an answer" >&2
    case "$6" in
      *image.version*) cat "$FAKE/label-${digest#sha256:}" ;;
      *) echo "$digest" ;;
    esac ;;
  create) # --tag NAME IMAGE@DIGEST
    echo "${6##*@}" > "$FAKE/tag-${5##*:}" ;;
  *) exit 9 ;;
esac
END
chmod 0755 "$TMP/bin/docker"
# image DIGIT LABEL: puts an image into the registry and prints its digest.
image() {
  local hex; hex="$(printf "%064d" 0 | tr 0 "$1")"
  echo "$2" > "$FAKE/label-$hex"
  echo "sha256:$hex"
}
name() { PATH="$TMP/bin:$PATH" "$ROOT/agent/scripts/release-tag.sh" registry.invalid/agent "$@" 2>&1; }
# tagged NAME: the digest NAME has, and nothing when it has none.
tagged() { cat "$FAKE/tag-$1" 2>/dev/null || true; }
a="$(image a 1.2.3)" b="$(image b 1.10.0)" c="$(image c 1.2.4)" d="$(image d 1.10.0)" e="$(image e 2.0.0-rc.1)" f="$(image f 2.0.0)"
check "a first release gets its version" name "$a" 1.2.3 true
check "and is the latest" test "$(tagged 1.2.3) $(tagged latest)" = "$a $a"
name "$b" 1.10.0 true >/dev/null || true
check "a newer one moves latest" test "$(tagged 1.10.0) $(tagged latest)" = "$b $b"
check "the same call again succeeds" name "$b" 1.10.0 true
out="$(name "$c" 1.2.4 true || true)"
check "a fix for an older version that was told latest gets its version alone" test "$(tagged 1.2.4) $(tagged latest)" = "$c $b"
has "and says why" "$out" 'names 1.10.0, which is newer than 1.2.4'
if name "$d" 1.10.0 true >/dev/null; then fail "another image of a released version is refused"; else ok "another image of a released version is refused"; fi
check "and nothing moved" test "$(tagged 1.10.0) $(tagged latest)" = "$b $b"
name "$e" 2.0.0-rc.1 false >/dev/null || true
check "a pre-release gets its version alone" test "$(tagged 2.0.0-rc.1) $(tagged latest)" = "$e $b"
if name "$e" 2.0.0-rc.1 true >/dev/null; then fail "a pre-release is never the latest"; else ok "a pre-release is never the latest"; fi
for label in dev unknown "" 9.9.9-rc.1; do
  image 9 "$label" > "$FAKE/tag-latest"
  if out="$(name "$f" 2.0.0 true)"; then fail "a latest whose version is \"$label\" stops it"; else has "a latest whose version is \"$label\" stops it" "$out" 'is not of the form 1.2.3'; fi
done
check "and is left as it is" test "$(tagged latest)" = "$(image 9 x)"
touch "$FAKE/broken"
if out="$(name "$f" 2.0.0 true)"; then fail "a registry that does not answer stops it"; else has "a registry that does not answer stops it" "$out" 'cannot find out'; fi

echo
if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED check(s) failed."
  exit 1
fi
echo "all checks passed"
