#!/usr/bin/env python3
"""Independent verifier for DeskDash deployment. Read-only; never writes."""

import argparse
import hashlib
import json
import os
import sys

PROJECT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC_PLUGIN = os.path.join(PROJECT, "kindle-plugin", "deskdash.koplugin")
SRC_CONFIG = os.path.join(PROJECT, "kindle-plugin", "deskdash_config.json")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def check(label, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + label + (("  " + detail) if detail else ""))
    return ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--volume", required=True)
    args = ap.parse_args()
    v = args.volume
    results = []

    plugin_dst = os.path.join(v, "koreader", "plugins", "deskdash.koplugin")
    config_dst = os.path.join(v, "koreader", "settings", "deskdash_config.json")

    results.append(check("plugin dir exists", os.path.isdir(plugin_dst), plugin_dst))
    results.append(check("config exists", os.path.isfile(config_dst), config_dst))

    if os.path.isdir(plugin_dst):
        src_files = []
        for root, _, files in os.walk(SRC_PLUGIN):
            for f in files:
                if f.startswith("._"):
                    continue
                src_files.append(os.path.relpath(os.path.join(root, f), SRC_PLUGIN))
        mismatches = []
        for rel in src_files:
            a = os.path.join(SRC_PLUGIN, rel)
            b = os.path.join(plugin_dst, rel)
            if not os.path.isfile(b) or sha256(a) != sha256(b):
                mismatches.append(rel)
        results.append(check("plugin bytes identical (%d files)" % len(src_files),
                             not mismatches, ",".join(mismatches[:5])))
        residue = []
        for root, _, files in os.walk(plugin_dst):
            for f in files:
                if f.startswith("._") or f.endswith(".pre-"):
                    residue.append(os.path.join(root, f))
        results.append(check("no AppleDouble residue", not residue, ",".join(residue[:5])))

    if os.path.isfile(config_dst):
        results.append(check("config bytes identical", sha256(SRC_CONFIG) == sha256(config_dst)))
        try:
            with open(config_dst, encoding="utf-8") as f:
                cfg = json.load(f)
            results.append(check("config service_base present",
                                 isinstance(cfg.get("service_base"), str) and cfg["service_base"].startswith("http://")))
            results.append(check("boot_dashboard enabled", cfg.get("boot_dashboard") is True))
        except (ValueError, OSError) as e:
            results.append(check("config JSON valid", False, str(e)))

    backups = os.path.join(PROJECT, "备份")
    results.append(check("backup directory exists", os.path.isdir(backups)))

    ok = all(results)
    print("\nVERDICT:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
