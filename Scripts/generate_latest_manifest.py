#!/usr/bin/env python3
"""Generate the static release manifest using only the Python standard library."""
import argparse
import json
from pathlib import Path
import re
from urllib.parse import quote


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("version", "tag", "dmg-name", "sha256-file", "notes-file", "output"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--repo", default="silence1422/GProCopilot")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?", args.version):
        parser.error("invalid version")
    if args.tag != "v" + args.version:
        parser.error("tag must match version")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", args.repo):
        parser.error("invalid repository")
    if Path(args.dmg_name).name != args.dmg_name or not args.dmg_name.endswith(".dmg"):
        parser.error("invalid dmg name")
    checksum = Path(args.sha256_file).read_text(encoding="utf-8")
    match = re.search(r"(?<![A-Za-z0-9])[0-9a-fA-F]{64}(?![A-Za-z0-9])", checksum)
    if not match:
        parser.error("sha256 file must contain a 64-digit hexadecimal hash")
    base = "https://github.com/" + args.repo + "/releases"
    manifest = {
        "schema_version": 1,
        "tag_name": args.tag,
        "version": args.version,
        "title": "GPro Copilot " + args.version,
        "body": Path(args.notes_file).read_bytes().decode("utf-8"),
        "html_url": base + "/tag/" + quote(args.tag, safe=""),
        "download_url": base + "/download/" + quote(args.tag, safe="") + "/" + quote(args.dmg_name, safe=""),
        "sha256": match.group().lower(),
    }
    encoded = json.dumps(manifest, ensure_ascii=False, indent=2) + "\n"
    decoded = json.loads(encoded)
    if not all(str(value).strip() for value in decoded.values()):
        parser.error("manifest fields must not be empty")
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(encoded, encoding="utf-8")


if __name__ == "__main__":
    main()
