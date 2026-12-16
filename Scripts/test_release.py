#!/usr/bin/env python3
"""Release mode/packaging boundary checks; never imports signing material."""
import json
import os
import sys
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
FIELDS = ("DEVID_CERT_P12_BASE64", "DEVID_CERT_PASSWORD", "DEVID_SIGNING_IDENTITY",
          "APPLE_TEAM_ID", "APPLE_ID", "APPLE_APP_SPECIFIC_PASSWORD")


class ReleaseTests(unittest.TestCase):
    def mode(self, values):
        env = {k: v for k, v in os.environ.items() if k not in FIELDS}
        env.update(values)
        return subprocess.run(["bash", str(ROOT / "Scripts/release_mode.sh")],
                              env=env, text=True, capture_output=True)

    def generate_manifest(self, tmp, checksum):
        (tmp / "checksum").write_text(checksum, encoding="utf-8")
        (tmp / "notes").write_text("## 更新\n\n原文 **保留**\n", encoding="utf-8")
        return subprocess.run([
            sys.executable, "-I", str(ROOT / "Scripts/generate_latest_manifest.py"),
            "--version", "1.0.6", "--tag", "v1.0.6",
            "--dmg-name", "GProCopilot-1.0.6-arm64.dmg",
            "--sha256-file", str(tmp / "checksum"), "--notes-file", str(tmp / "notes"),
            "--output", str(tmp / "latest.json")], capture_output=True, text=True)

    def test_manifest_preserves_notes_and_normalizes_hash(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            result = self.generate_manifest(tmp, "AB" * 32 + "  image.dmg\n")
            self.assertEqual(result.returncode, 0, result.stderr)
            manifest = json.loads((tmp / "latest.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["schema_version"], 1)
            self.assertEqual(manifest["version"], "1.0.6")
            self.assertEqual(manifest["tag_name"], "v1.0.6")
            self.assertEqual(manifest["title"], "GPro Copilot 1.0.6")
            self.assertEqual(manifest["sha256"], "ab" * 32)
            self.assertEqual(manifest["body"], (tmp / "notes").read_text(encoding="utf-8"))
            self.assertEqual(manifest["html_url"], "https://github.com/silence1422/GProCopilot/releases/tag/v1.0.6")
            self.assertEqual(manifest["download_url"], "https://github.com/silence1422/GProCopilot/releases/download/v1.0.6/GProCopilot-1.0.6-arm64.dmg")
            self.assertTrue(all(manifest.values()))

    def test_manifest_rejects_invalid_hash_without_output(self):
        for checksum in ["", "a" * 63, "a" * 65, "g" * 64]:
            with self.subTest(checksum=checksum), tempfile.TemporaryDirectory() as directory:
                tmp = Path(directory)
                result = self.generate_manifest(tmp, checksum)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((tmp / "latest.json").exists())

    def test_release_workflow_generates_and_publishes_manifest(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        generation = workflow.index("python3 -I Scripts/generate_latest_manifest.py")
        self.assertLess(workflow.index("name: Build, sign and package"), generation)
        self.assertLess(generation, workflow.index("uses: actions/upload-artifact@v4"))
        self.assertIn(".build/release/latest.json", workflow.split("uses: actions/upload-artifact@v4")[1].split("- name: Publish")[0])
        self.assertIn(".build/release/latest.json", workflow.split("files: |")[1])
        self.assertIn("fail_on_unmatched_files: true", workflow)

    def test_no_credentials_selects_adhoc(self):
        result = self.mode({})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "adhoc")

    def test_every_partial_configuration_fails(self):
        for missing in FIELDS:
            with self.subTest(missing=missing):
                result = self.mode({k: "non-secret-fixture" for k in FIELDS if k != missing})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("incomplete", result.stderr)
                self.assertNotIn("non-secret-fixture", result.stdout + result.stderr)

    def test_full_configuration_selects_developer_id(self):
        result = self.mode({k: "non-secret-fixture" for k in FIELDS})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "developer-id")

    def test_notary_rejects_invalid_result_even_when_tool_exits_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            tool = tmp / "xcrun"
            tool.write_text('#!/bin/bash\nprintf \'%s\\n\' \'{"status":"Invalid"}\'\n')
            tool.chmod(0o755)
            env = dict(os.environ, PATH=str(tmp) + ":" + os.environ["PATH"],
                       APPLE_ID="fixture", APPLE_TEAM_ID="fixture", APPLE_APP_SPECIFIC_PASSWORD="fixture")
            result = subprocess.run(["bash", str(ROOT / "Scripts/notarize.sh"), str(tmp / "input.zip")],
                                    env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("not accepted", result.stderr)
            tool.write_text('#!/bin/bash\nprintf \'%s\\n\' \'{"status":"Accepted"}\'\n')
            result = subprocess.run(["bash", str(ROOT / "Scripts/notarize.sh"), str(tmp / "input.zip")],
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_package_rejects_unsafe_version_before_creating_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "output"
            result = subprocess.run(["bash", str(ROOT / "Scripts/package_dmg.sh"),
                                     "../../bad", "/does/not/exist.app", str(target)],
                                    text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("version", result.stderr)
            self.assertFalse(target.exists())

    def test_package_has_app_applications_link_and_matching_checksum(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            app = tmp / "GPro Copilot.app"
            app.mkdir()
            (app / "fixture").write_text("bundle input")
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            dmgbuild = bin_dir / "dmgbuild"
            dmgbuild.write_text('''#!/bin/bash
set -eu
[ "$1" = -s ]
settings="$2"
volume="$3"
out="$4"
[ "$volume" = "GPro Copilot" ]
[ -s "$settings" ]
grep -q "Applications" "$settings"
! grep -q "LICENSE" "$settings"
! grep -q "THIRD_PARTY_NOTICES" "$settings"
[ -d "$GPRO_DMG_APP" ]
[ -s "$GPRO_DMG_BACKGROUND" ]
printf 'controlled disk image' > "$out"
''')
            dmgbuild.chmod(0o755)
            out = tmp / "output"
            env = dict(os.environ, PATH=str(bin_dir) + ":" + os.environ["PATH"])
            result = subprocess.run(["bash", str(ROOT / "Scripts/package_dmg.sh"),
                                     "1.0.0", str(app), str(out)], env=env,
                                    text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((out / "GProCopilot-1.0.0-arm64.dmg").is_file())
            check = subprocess.run(["shasum", "-a", "256", "-c", "GProCopilot-1.0.0-arm64.dmg.sha256"],
                                   cwd=out, capture_output=True, text=True)
            self.assertEqual(check.returncode, 0, check.stderr)


if __name__ == "__main__":
    unittest.main()
