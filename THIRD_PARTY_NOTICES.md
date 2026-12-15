# Third-party notices

The MIT license at the repository root applies to this project's original code, not to third-party binaries, SDKs, tools, trademarks, or system frameworks.

## Android Debug Bridge (adb) / Android SDK Platform-Tools

The macOS application bundles the `adb` executable copied from an installed Android SDK Platform-Tools package. Its accompanying `NOTICE.txt` is copied without modification to:

```text
GPro Copilot.app/Contents/Resources/runtime/adb-NOTICE.txt
```

That notice contains the upstream copyright and license texts for adb and its included dependencies. Both the binary and its matching notice are required by the build. They are generated runtime resources, not project-owned MIT source.

- Project/source: https://android.googlesource.com/platform/packages/modules/adb/
- Platform-Tools: https://developer.android.com/tools/releases/platform-tools
- Android SDK terms: https://developer.android.com/studio/terms

## Build and release tools

XcodeGen, Android SDK Platform-Tools, and the GitHub Actions referenced by the workflows are build-time dependencies. Their licenses and terms remain with their respective upstream projects. The device-agent APK is fetched as a prebuilt, signed release artifact from `silence1422/GProCopilotAgent`; its source and license are maintained in that repository.

- XcodeGen: https://github.com/yonaskolb/XcodeGen
- GProCopilotAgent: https://github.com/silence1422/GProCopilotAgent
- actions/checkout: https://github.com/actions/checkout
- actions/upload-artifact: https://github.com/actions/upload-artifact
- softprops/action-gh-release: https://github.com/softprops/action-gh-release

## Device and platform interfaces

Android and Apple system frameworks and the display's MediaTek / Redmi services are accessed at runtime. No pulled firmware, vendor framework archive, vendor JNI shared library, or private signing material is included in this repository. Redmi, MediaTek, Apple, Android and related marks belong to their respective owners.
