#!/usr/bin/env bash
## Smoke checks for the contagent image, entrypoint, and launcher.
##
## Runs throwaway sessions against a temporary workspace through ./contagent,
## under a separate Compose project and subnet, so it never touches your real
## agent-home volume or collides with a session you have open. Build first:
##   docker compose build && ./smoketest.sh
set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
export COMPOSE_PROJECT_NAME=contagent-smoketest
export DOCKER_SUBNET="${SMOKETEST_SUBNET:-10.213.8.0/24}"

ws="$(mktemp -d)"
ws="$(cd "$ws" && pwd -P)"

## As root, test the mapped-user path with a regular uid instead: HOST_UID=0
## deliberately skips the mapping.
if [ "$(id -u)" = 0 ]; then
    export HOST_UID=1000 HOST_GID=1000
    chown 1000:1000 "$ws"
else
    export HOST_UID="$(id -u)" HOST_GID="$(id -g)"
fi

cleanup() {
    docker ps -aq --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" |
        xargs docker rm -f >/dev/null 2>&1
    docker compose --project-directory "$REPO_DIR" down -v --remove-orphans >/dev/null 2>&1
    rm -rf "$ws"
}
trap cleanup EXIT

session() { "$REPO_DIR/contagent" -w "$ws" "$@" </dev/null; }

failures=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; failures=$((failures + 1)); }

## Drop Compose's "Container ... Created" progress lines from error output.
quiet() { grep -vE '^ *(Container|Volume|Network) ' || true; }

## check NAME CMD... -- passes when CMD exits 0.
check() {
    local name="$1" out; shift
    if out="$("$@" 2>&1)"; then pass "$name"; else fail "$name" "$(printf '%s\n' "$out" | quiet | tail -3)"; fi
}

## expect NAME WANT CMD... -- passes when CMD prints exactly WANT on stdout.
expect() {
    local name="$1" want="$2" got; shift 2
    got="$("$@" 2>/dev/null | tr -d '\r')"
    if [ "$got" = "$want" ]; then pass "$name"; else fail "$name" "want '$want', got '$got'"; fi
}

expect "container uid matches host"   "$HOST_UID" session id -u
expect "container gid matches host"   "$HOST_GID" session id -g
expect "workspace mounted at host path" "$ws"     session pwd

session touch smoketest-file >/dev/null 2>&1
expect "workspace files owned by host user" "$HOST_UID" \
    sh -c "ls -ln '$ws/smoketest-file' 2>&1 | awk '{print \$3}'"

check "core tools on PATH" session bash -c \
    'for t in git gh python3 pip uv pytest ruff rg jq node npm docker; do
         command -v "$t" >/dev/null || { echo "missing: $t"; exit 1; }
     done'
check "an agent CLI is installed" session sh -c 'ls /opt/npm-global/bin | grep -q .'

check "no Docker socket by default" session sh -c '[ ! -e /var/run/docker.sock ]'
if [ -S /var/run/docker.sock ]; then
    check "--docker reaches host daemon" session --docker docker version
else
    printf 'SKIP  --docker reaches host daemon (no /var/run/docker.sock on host)\n'
fi

check "passwordless sudo when enabled"  env AGENT_SUDO=1 "$REPO_DIR/contagent" -w "$ws" sudo -n true
check "no sudo with AGENT_SUDO=0"       env AGENT_SUDO=0 "$REPO_DIR/contagent" -w "$ws" \
    sh -c '! sudo -n true 2>/dev/null'

## A long-running session, then a second shell into it.
session sleep 120 >/dev/null 2>&1 &
for _ in $(seq 1 30); do
    [ -n "$(docker ps -q --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME")" ] && break
    sleep 1
done
expect "--attach joins the running session as the mapped user" "$HOST_UID" session --attach id -u
check "second launch for the same workspace is refused" sh -c "! '$REPO_DIR/contagent' -w '$ws' true </dev/null"

echo
if [ "$failures" -eq 0 ]; then
    echo "All checks passed."
else
    echo "$failures check(s) failed."
    exit 1
fi
