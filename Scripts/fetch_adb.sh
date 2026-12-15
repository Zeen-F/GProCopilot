#!/bin/bash
# 从已安装的 platform-tools 复制 adb 与配套许可证，不在构建中隐式下载二进制。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/Resources/runtime"
copy_platform_tools() {
    local directory="$1"
    mkdir -p "$DEST"
    cp "$directory/adb" "$DEST/adb"
    cp "$directory/NOTICE.txt" "$DEST/adb-NOTICE.txt"
    chmod +x "$DEST/adb"
    exit 0
}
for SDK in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" \
    "$HOME/Library/Android/sdk" \
    /opt/homebrew/share/android-commandlinetools \
    /usr/local/share/android-commandlinetools; do
    if [ -n "$SDK" ] && [ -x "$SDK/platform-tools/adb" ] && [ -s "$SDK/platform-tools/NOTICE.txt" ]; then
        copy_platform_tools "$SDK/platform-tools"
    fi
done
for DIRECTORY in /opt/homebrew/Caskroom/android-platform-tools/*/platform-tools \
    /usr/local/Caskroom/android-platform-tools/*/platform-tools; do
    if [ -x "$DIRECTORY/adb" ] && [ -s "$DIRECTORY/NOTICE.txt" ]; then
        copy_platform_tools "$DIRECTORY"
    fi
done
printf '%s\n' 'fetch_adb: install Android Platform-Tools including NOTICE.txt (for example: brew install --cask android-platform-tools) before building.' >&2
exit 1
