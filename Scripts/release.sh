#!/bin/bash
# 构建可分发 macOS App；Apple 签名材料只存在于 CI 临时目录/keychain。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VERSION="${1:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$ ]] || {
    printf '%s\n' 'release: invalid version' >&2; exit 1;
}
MODE="$("$ROOT/Scripts/release_mode.sh")"
./Scripts/fetch_agent.sh
DD="${GPRO_RELEASE_DERIVED_DATA:-$ROOT/.build/release-derived-data}"
OUT="${GPRO_RELEASE_OUTPUT:-$ROOT/.build/release}"
HARDENED=NO
[ "$MODE" != developer-id ] || HARDENED=YES
xcodebuild clean build -project GProCopilot.xcodeproj -scheme GProCopilot \
    -destination 'platform=macOS,arch=arm64' -configuration Release -derivedDataPath "$DD" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO \
    ENABLE_HARDENED_RUNTIME="$HARDENED" MARKETING_VERSION="${VERSION%%-*}" \
    CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER:-1}"
APP="$DD/Build/Products/Release/GPro Copilot.app"
[ "$(lipo -archs "$APP/Contents/MacOS/GPro Copilot")" = arm64 ] || {
    printf '%s\n' 'release: unexpected application architecture' >&2; exit 1;
}
if [ "$MODE" = developer-id ]; then
    case "$DEVID_SIGNING_IDENTITY" in
        'Developer ID Application: '*) ;;
        *) printf '%s\n' 'release: Developer ID Application identity required' >&2; exit 1 ;;
    esac
    WORK="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/gpro-sign.XXXXXX")"
    chmod 700 "$WORK"
    KEYCHAIN="$WORK/signing.keychain-db"
    # 记录原搜索列表，退出时恢复；不读取本地证书目录。
    security list-keychains -d user > "$WORK/keychains.txt"
    restore_keychains() {
        local line item
        local original=()
        while IFS= read -r line; do
            item="${line#*\"}"; item="${item%\"*}"
            [ -z "$item" ] || original+=("$item")
        done < "$WORK/keychains.txt"
        if [ "${#original[@]}" -gt 0 ]; then security list-keychains -d user -s "${original[@]}"; fi
        security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
        rm -rf "$WORK"
    }
    trap restore_keychains EXIT
    umask 077
    printf '%s' "$DEVID_CERT_P12_BASE64" | base64 --decode > "$WORK/certificate.p12"
    KEYCHAIN_PASSWORD="$(openssl rand -hex 32)"
    security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
    security set-keychain-settings -lut 21600 "$KEYCHAIN"
    security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
    security import "$WORK/certificate.p12" -k "$KEYCHAIN" -P "$DEVID_CERT_PASSWORD" \
        -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
        -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
    security list-keychains -d user -s "$KEYCHAIN"
    codesign --force --options runtime --timestamp --keychain "$KEYCHAIN" \
        --sign "$DEVID_SIGNING_IDENTITY" "$APP/Contents/Resources/runtime/adb"
    codesign --force --options runtime --timestamp --keychain "$KEYCHAIN" \
        --sign "$DEVID_SIGNING_IDENTITY" "$APP"
    codesign --verify --deep --strict --verbose=2 "$APP"
    ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
    "$ROOT/Scripts/notarize.sh" "$WORK/notarize.zip"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl --assess --type execute --verbose=2 "$APP"
else
    codesign --force --sign - "$APP/Contents/Resources/runtime/adb"
    codesign --force --sign - "$APP"
    codesign --verify --deep --strict --verbose=2 "$APP"
fi
"$ROOT/Scripts/package_dmg.sh" "$VERSION" "$APP" "$OUT"
if [ "$MODE" = developer-id ]; then
    DMG="$OUT/GProCopilot-${VERSION}-arm64.dmg"
    codesign --force --timestamp --keychain "$KEYCHAIN" --sign "$DEVID_SIGNING_IDENTITY" "$DMG"
    "$ROOT/Scripts/notarize.sh" "$DMG"
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    (cd "$OUT" && shasum -a 256 "GProCopilot-${VERSION}-arm64.dmg" > "GProCopilot-${VERSION}-arm64.dmg.sha256")
fi
