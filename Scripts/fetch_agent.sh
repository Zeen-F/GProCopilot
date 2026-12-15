#!/bin/bash
# 按 Resources/agent_release.lock 获取并校验已签名 Agent 运行时。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCK="$ROOT/Resources/agent_release.lock"
fail() { printf 'fetch_agent: %s\n' "$*" >&2; exit 1; }

[ -f "$LOCK" ] || fail "missing lock file: $LOCK"
lock_value() {
    sed -n "s/^$1=//p" "$LOCK" | tr -d '[:space:]'
}
AGENT_REPO="$(lock_value AGENT_REPO)"
AGENT_TAG="$(lock_value AGENT_TAG)"
AGENT_VERSION_CODE="$(lock_value AGENT_VERSION_CODE)"
AGENT_APK_SHA256="$(lock_value AGENT_APK_SHA256)"
[ -n "$AGENT_REPO" ] || fail 'AGENT_REPO is missing from lock file'
[ -n "$AGENT_TAG" ] || fail 'AGENT_TAG is missing from lock file'
[[ "$AGENT_VERSION_CODE" =~ ^[1-9][0-9]*$ ]] || fail "invalid AGENT_VERSION_CODE: $AGENT_VERSION_CODE"
[[ "$AGENT_APK_SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || fail 'AGENT_APK_SHA256 must be a 64-character hex digest'
AGENT_APK_SHA256="$(printf '%s' "$AGENT_APK_SHA256" | tr 'A-F' 'a-f')"

OUT="${GPRO_AGENT_RUNTIME_DIR:-$ROOT/.build/agent-runtime}"
case "$OUT" in /*) ;; *) OUT="$ROOT/$OUT" ;; esac
APK="$OUT/GProCopilotAgent.apk"
VERSION_FILE="$OUT/agent_version.txt"
sha256_of() {
    shasum -a 256 "$1" | awk '{print $1}' | tr 'A-F' 'a-f'
}

if [ -f "$APK" ] && [ -f "$VERSION_FILE" ] \
    && [ "$(sha256_of "$APK")" = "$AGENT_APK_SHA256" ] \
    && [ "$(tr -d '[:space:]' < "$VERSION_FILE")" = "$AGENT_VERSION_CODE" ]; then
    printf 'fetch_agent: verified cache %s\n' "$OUT"
    exit 0
fi

mkdir -p "$OUT"
TMP=""
VERSION_TMP=""
cleanup() {
    [ -z "$TMP" ] || rm -f "$TMP"
    [ -z "$VERSION_TMP" ] || rm -f "$VERSION_TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

TMP="$(mktemp "$OUT/.GProCopilotAgent.apk.XXXXXX")"
if [ -n "${GPRO_AGENT_LOCAL_APK:-}" ]; then
    cp "$GPRO_AGENT_LOCAL_APK" "$TMP"
else
    curl -fsSL --retry 3 --connect-timeout 15 \
        -o "$TMP" \
        "https://github.com/${AGENT_REPO}/releases/download/${AGENT_TAG}/GProCopilotAgent.apk"
fi
ACTUAL_SHA256="$(sha256_of "$TMP")"
[ "$ACTUAL_SHA256" = "$AGENT_APK_SHA256" ] || \
    fail "SHA-256 mismatch: expected $AGENT_APK_SHA256, got $ACTUAL_SHA256"
chmod 644 "$TMP"
mv -f "$TMP" "$APK"
TMP=""

VERSION_TMP="$(mktemp "$OUT/.agent_version.txt.XXXXXX")"
printf '%s\n' "$AGENT_VERSION_CODE" > "$VERSION_TMP"
chmod 644 "$VERSION_TMP"
mv -f "$VERSION_TMP" "$VERSION_FILE"
VERSION_TMP=""
printf 'fetch_agent: verified %s\n' "$OUT"
