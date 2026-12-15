#!/bin/bash
# 全量源码验证；锁定设备端 Agent 从 GProCopilotAgent Release 拉取并校验。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
[ "$(uname -m)" = arm64 ] || {
    printf '%s\n' 'ci_build: native arm64 runner required for the arm64 XCTest destination.' >&2; exit 1;
}
./Scripts/fetch_agent.sh
python3 -I Scripts/test_runtime.py
python3 -I Scripts/test_release.py
./Scripts/fetch_adb.sh
xcodegen generate
DD="${GPRO_DERIVED_DATA:-$ROOT/.build/ci-derived-data}"
COMMON=(-project GProCopilot.xcodeproj -scheme GProCopilot
        -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DD")
xcodebuild clean build "${COMMON[@]}" -configuration Debug
xcodebuild clean build "${COMMON[@]}" -configuration Release CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
xcodebuild test "${COMMON[@]}" -configuration Debug
