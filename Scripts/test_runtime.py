#!/usr/bin/env python3
"""Exercise lock-file fetching and runtime embedding without network or keys."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


def sha256(data):
    return hashlib.sha256(data).hexdigest()


class RuntimeTests(unittest.TestCase):
    APK = b"verified signed release agent fixture\n"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.cwd = self.root / "unrelated-cwd"
        self.cwd.mkdir()
        (self.root / "Scripts").mkdir()
        for name in ("fetch_agent.sh", "embed_runtime.sh", "fetch_adb.sh"):
            source = ROOT / "Scripts" / name
            if source.exists():
                target = self.root / "Scripts" / name
                shutil.copy2(source, target)
                target.chmod(0o755)
        (self.root / "Resources").mkdir()
        self.lock = self.root / "Resources/agent_release.lock"
        self.apk_sha = sha256(self.APK)
        self.write_lock()

        self.source = self.root / "source-agent.apk"
        self.source.write_bytes(self.APK)
        self.runtime = self.root / ".build/agent-runtime"
        self.curl_log = self.root / "curl.log"
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.fake_curl = self.bin / "curl"
        self.fake_curl.write_text('''#!/bin/bash
set -euo pipefail
printf '%s\\n' "$*" >> "${CURL_LOG:-/dev/null}"
out=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) out="${2:-}"; shift 2 ;;
        *) shift ;;
    esac
done
[ -n "${GPRO_FAKE_CURL_SOURCE:-}" ] || exit 97
[ -n "$out" ] || exit 2
cp "$GPRO_FAKE_CURL_SOURCE" "$out"
''')
        self.fake_curl.chmod(0o755)

        common = self.root / "Resources/runtime"
        common.mkdir()
        (common / "adb").write_bytes(b"adb fixture")
        (common / "adb").chmod(0o755)
        (common / "adb-NOTICE.txt").write_text("adb license fixture\n")
        (self.root / "LICENSE").write_text("license fixture\n")
        (self.root / "THIRD_PARTY_NOTICES.md").write_text("notices fixture\n")

        self.env = {k: v for k, v in os.environ.items()
                    if k not in ("GPRO_AGENT_RUNTIME_DIR", "GPRO_AGENT_LOCAL_APK",
                                 "GPRO_FAKE_CURL_SOURCE", "CURL_LOG")}
        self.env["PATH"] = str(self.bin) + ":" + self.env["PATH"]
        self.env["CURL_LOG"] = str(self.curl_log)

    def write_lock(self, repo="example/TestRepo", tag="v9.9", code="42", sha=None):
        sha = self.apk_sha if sha is None else sha
        self.lock.write_text(
            f"AGENT_REPO={repo}\nAGENT_TAG={tag}\n"
            f"AGENT_VERSION_CODE={code}\nAGENT_APK_SHA256={sha}\n")

    def run_fetch(self, extra_env=None):
        env = dict(self.env)
        env.update(extra_env or {})
        return subprocess.run(
            ["bash", str(self.root / "Scripts/fetch_agent.sh")],
            cwd=self.cwd, env=env, capture_output=True, text=True)

    def run_embed(self, configuration, destination, extra_env=None):
        env = dict(self.env)
        env.update(extra_env or {})
        return subprocess.run(
            ["bash", str(self.root / "Scripts/embed_runtime.sh"),
             configuration, str(destination)],
            cwd=self.cwd, env=env, capture_output=True, text=True)

    def runtime_files(self, runtime=None):
        directory = self.runtime if runtime is None else runtime
        return sorted(p.name for p in directory.iterdir()) if directory.exists() else []

    def test_fetch_uses_local_apk_and_writes_verified_version(self):
        result = self.run_fetch({"GPRO_AGENT_LOCAL_APK": str(self.source),
                                 "GPRO_FAKE_CURL_SOURCE": str(self.source)})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.runtime / "GProCopilotAgent.apk").read_bytes(), self.APK)
        self.assertEqual((self.runtime / "agent_version.txt").read_text().strip(), "42")
        self.assertEqual(self.runtime_files(), ["GProCopilotAgent.apk", "agent_version.txt"])
        self.assertFalse(self.curl_log.exists(), "local APK injection must not download")

    def test_cache_hit_skips_local_input_and_download(self):
        self.runtime.mkdir(parents=True)
        (self.runtime / "GProCopilotAgent.apk").write_bytes(self.APK)
        (self.runtime / "agent_version.txt").write_text(" 42\n")
        result = self.run_fetch({"GPRO_AGENT_LOCAL_APK": str(self.root / "missing.apk")})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.runtime / "GProCopilotAgent.apk").read_bytes(), self.APK)
        self.assertFalse(self.curl_log.exists(), "a verified cache hit must not download")

    def test_custom_runtime_path_is_resolved_relative_to_repository_root(self):
        result = self.run_fetch({
            "GPRO_AGENT_RUNTIME_DIR": "custom/runtime",
            "GPRO_AGENT_LOCAL_APK": str(self.source),
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        custom = self.root / "custom/runtime"
        self.assertEqual((custom / "GProCopilotAgent.apk").read_bytes(), self.APK)
        self.assertEqual((custom / "agent_version.txt").read_text().strip(), "42")
        self.assertFalse((self.cwd / "custom").exists())

    def test_sha256_mismatch_is_rejected_without_writing_targets(self):
        tampered = self.root / "tampered.apk"
        tampered.write_bytes(b"tampered")
        result = self.run_fetch({"GPRO_AGENT_LOCAL_APK": str(tampered)})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SHA-256", result.stderr)
        self.assertFalse((self.runtime / "GProCopilotAgent.apk").exists())
        self.assertFalse((self.runtime / "agent_version.txt").exists())

        self.runtime.mkdir(parents=True, exist_ok=True)
        old_apk = b"previous bad cache"
        (self.runtime / "GProCopilotAgent.apk").write_bytes(old_apk)
        (self.runtime / "agent_version.txt").write_text("41\n")
        result = self.run_fetch({"GPRO_AGENT_LOCAL_APK": str(tampered)})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.runtime / "GProCopilotAgent.apk").read_bytes(), old_apk)
        self.assertEqual((self.runtime / "agent_version.txt").read_text(), "41\n")
        self.assertEqual(self.runtime_files(), ["GProCopilotAgent.apk", "agent_version.txt"])

    def test_invalid_lock_values_are_rejected(self):
        cases = {
            "zero version": {"code": "0"},
            "negative version": {"code": "-1"},
            "nonnumeric version": {"code": "12x"},
            "empty version": {"code": ""},
            "short hash": {"sha": "a" * 63},
            "nonhex hash": {"sha": "g" * 64},
        }
        for name, modification in cases.items():
            with self.subTest(name=name):
                self.write_lock(**modification)
                runtime = self.root / f"runtime-{name.replace(' ', '-')}"
                result = self.run_fetch({
                    "GPRO_AGENT_RUNTIME_DIR": str(runtime),
                    "GPRO_AGENT_LOCAL_APK": str(self.source),
                })
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.runtime_files(runtime), [])

    def test_download_uses_locked_release_url_and_atomically_verifies(self):
        self.write_lock(repo="silence1422/GProCopilotAgent", tag="v2.0", code="12")
        result = self.run_fetch({"GPRO_FAKE_CURL_SOURCE": str(self.source)})
        self.assertEqual(result.returncode, 0, result.stderr)
        log = self.curl_log.read_text()
        self.assertIn("-fsSL", log)
        self.assertIn("--retry 3", log)
        self.assertIn("--connect-timeout 15", log)
        self.assertIn(
            "https://github.com/silence1422/GProCopilotAgent/releases/download/v2.0/GProCopilotAgent.apk",
            log)
        self.assertEqual((self.runtime / "GProCopilotAgent.apk").read_bytes(), self.APK)
        self.assertEqual((self.runtime / "agent_version.txt").read_text().strip(), "12")
        self.assertEqual(self.runtime_files(), ["GProCopilotAgent.apk", "agent_version.txt"])

    def test_download_failure_cleans_temporary_file(self):
        result = self.run_fetch()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.runtime_files(), [])

    def test_embed_uses_custom_runtime_for_both_configurations(self):
        runtime = self.root / "custom/runtime"
        runtime.mkdir(parents=True)
        (runtime / "GProCopilotAgent.apk").write_bytes(self.APK)
        (runtime / "agent_version.txt").write_text("42\n")
        env = {
            "GPRO_AGENT_RUNTIME_DIR": "custom/runtime",
            "GPRO_AGENT_LOCAL_APK": str(self.root / "must-not-fetch.apk"),
        }
        for configuration in ("Debug", "Release"):
            with self.subTest(configuration=configuration):
                destination = self.root / "bundles" / configuration / "runtime"
                result = self.run_embed(configuration, destination, env)
                self.assertEqual(result.returncode, 0, result.stderr)
                embedded = destination / "GProCopilotAgent.apk"
                self.assertEqual(embedded.read_bytes(), self.APK)
                self.assertEqual(sha256(embedded.read_bytes()), self.apk_sha)
                self.assertEqual((destination / "agent_version.txt").read_text().strip(), "42")
                self.assertTrue(os.access(destination / "adb", os.X_OK))
                self.assertEqual((destination / "adb").read_bytes(), b"adb fixture")
                self.assertEqual((destination / "adb-NOTICE.txt").read_text(), "adb license fixture\n")
                self.assertEqual((destination.parent / "LICENSE").read_text(), "license fixture\n")
                self.assertEqual((destination.parent / "THIRD_PARTY_NOTICES.md").read_text(), "notices fixture\n")
        self.assertFalse(self.curl_log.exists())

    def test_embed_fetches_missing_or_stale_runtime_and_rejects_tampered_input(self):
        destination = self.root / "bundles/Debug/runtime"
        result = self.run_embed("Debug", destination, {"GPRO_AGENT_LOCAL_APK": str(self.source)})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((destination / "GProCopilotAgent.apk").read_bytes(), self.APK)
        self.assertEqual((self.runtime / "agent_version.txt").read_text().strip(), "42")

        self.runtime.mkdir(parents=True, exist_ok=True)
        (self.runtime / "GProCopilotAgent.apk").write_bytes(b"stale APK")
        (self.runtime / "agent_version.txt").write_text("41\n")
        stale_destination = self.root / "bundles/Release/runtime"
        result = self.run_embed("Release", stale_destination, {"GPRO_AGENT_LOCAL_APK": str(self.source)})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((stale_destination / "GProCopilotAgent.apk").read_bytes(), self.APK)

        tampered = self.root / "tampered.apk"
        tampered.write_bytes(b"tampered")
        (self.runtime / "GProCopilotAgent.apk").write_bytes(b"invalid")
        (self.runtime / "agent_version.txt").write_text("41\n")
        rejected_destination = self.root / "bundles/Bad/runtime"
        result = self.run_embed("Debug", rejected_destination, {"GPRO_AGENT_LOCAL_APK": str(tampered)})
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(rejected_destination.exists())

    def test_embed_rejects_invalid_configuration(self):
        result = self.run_embed("Profile", self.root / "bad-destination")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "bad-destination").exists())

    def test_fetch_adb_copies_sdk_platform_tools_without_network(self):
        sdk = self.root / "sdk"
        platform_tools = sdk / "platform-tools"
        platform_tools.mkdir(parents=True)
        adb = platform_tools / "adb"
        adb.write_bytes(b"installed platform-tools fixture")
        adb.chmod(0o755)
        (platform_tools / "NOTICE.txt").write_text("platform-tools license fixture\n")
        env = dict(self.env, ANDROID_HOME=str(sdk))
        env.pop("ANDROID_SDK_ROOT", None)
        result = subprocess.run(["bash", str(self.root / "Scripts/fetch_adb.sh")],
                                env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "Resources/runtime/adb").read_bytes(), adb.read_bytes())
        self.assertEqual((self.root / "Resources/runtime/adb-NOTICE.txt").read_text(),
                         "platform-tools license fixture\n")
        self.assertFalse(self.curl_log.exists())


if __name__ == "__main__":
    unittest.main()
