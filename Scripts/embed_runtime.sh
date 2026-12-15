#!/bin/bash
# 校验锁定 Agent 运行时并复制到目标 bundle，供 Xcode 随后统一签名。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { printf 'embed_runtime: %s\n' "$*" >&2; exit 1; }

case "${1:-}" in
    Debug|Release) ;;
    *) fail 'expected Debug|Release and destination' ;;
esac
DEST="${2:?bundle runtime destination required}"

INPUT="${GPRO_AGENT_RUNTIME_DIR:-$ROOT/.build/agent-runtime}"
case "$INPUT" in /*) ;; *) INPUT="$ROOT/$INPUT" ;; esac
LOCK="$ROOT/Resources/agent_release.lock"
[ -f "$LOCK" ] || fail "missing lock file: $LOCK"
lock_value() {
    sed -n "s/^$1=//p" "$LOCK" | tr -d '[:space:]'
}
AGENT_VERSION_CODE="$(lock_value AGENT_VERSION_CODE)"
AGENT_APK_SHA256="$(lock_value AGENT_APK_SHA256)"
[[ "$AGENT_VERSION_CODE" =~ ^[1-9][0-9]*$ ]] || fail "invalid AGENT_VERSION_CODE in lock file: $AGENT_VERSION_CODE"
[[ "$AGENT_APK_SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || fail 'invalid AGENT_APK_SHA256 in lock file'
AGENT_APK_SHA256="$(printf '%s' "$AGENT_APK_SHA256" | tr 'A-F' 'a-f')"

runtime_valid() {
    local apk="$INPUT/GProCopilotAgent.apk"
    local version="$INPUT/agent_version.txt"
    [ -s "$apk" ] && [ -f "$version" ] || return 1
    [ "$(tr -d '[:space:]' < "$version")" = "$AGENT_VERSION_CODE" ] || return 1
    local actual
    actual="$(shasum -a 256 "$apk" | awk '{print $1}' | tr 'A-F' 'a-f')"
    [ "$actual" = "$AGENT_APK_SHA256" ]
}

if ! runtime_valid; then
    GPRO_AGENT_RUNTIME_DIR="$INPUT" "$ROOT/Scripts/fetch_agent.sh"
fi
runtime_valid || fail 'runtime does not match Resources/agent_release.lock after fetch'

[ -s "$ROOT/Resources/runtime/adb" ] && [ -x "$ROOT/Resources/runtime/adb" ] || {
    fail 'bundled adb missing or not executable';
}
[ -s "$ROOT/Resources/runtime/adb-NOTICE.txt" ] || {
    fail 'adb license notice missing';
}

runtime_valid || fail 'runtime changed before embedding'
mkdir -p "$DEST"
cp "$ROOT/Resources/runtime/adb-NOTICE.txt" "$DEST/adb-NOTICE.txt"
cp "$INPUT/GProCopilotAgent.apk" "$DEST/GProCopilotAgent.apk"
cp "$INPUT/agent_version.txt" "$DEST/agent_version.txt"
[ "$(shasum -a 256 "$DEST/GProCopilotAgent.apk" | awk '{print $1}' | tr 'A-F' 'a-f')" = "$AGENT_APK_SHA256" ] || \
    fail 'embedded APK does not match lock SHA-256'
[ "$(tr -d '[:space:]' < "$DEST/agent_version.txt")" = "$AGENT_VERSION_CODE" ] || \
    fail 'embedded version does not match lock file'
cp "$ROOT/Resources/runtime/adb" "$DEST/adb"
chmod +x "$DEST/adb"
for FILE in LICENSE THIRD_PARTY_NOTICES.md; do
    [ -s "$ROOT/$FILE" ] || {
        fail "$FILE missing from distribution";
    }
    cp "$ROOT/$FILE" "$(dirname "$DEST")/$FILE"
done
