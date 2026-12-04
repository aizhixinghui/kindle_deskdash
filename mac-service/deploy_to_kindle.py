#!/usr/bin/env python3
"""Copy DeskDash to a mounted Kindle. Dry-run by default; --apply writes.

Five-step discipline (see kindle skill L01): backup, dry-run, write,
verify with a separate verifier, permission/residue check.
"""

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
from datetime import datetime

PROJECT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC_PLUGIN = os.path.join(PROJECT, "kindle-plugin", "deskdash.koplugin")
SRC_CONFIG = os.path.join(PROJECT, "kindle-plugin", "deskdash_config.json")
BACKUP_ROOT = os.path.join(PROJECT, "备份")
VERIFIER = os.path.join(PROJECT, "mac-service", "verify_kindle.py")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def find_volume(explicit):
    if explicit:
        return explicit
    candidates = []
    for name in os.listdir("/Volumes"):
        path = os.path.join("/Volumes", name)
        if os.path.isdir(os.path.join(path, "koreader")):
            candidates.append(path)
    if len(candidates) == 1:
        return candidates[0]
    return None


def plan(volume):
    return [
        (SRC_PLUGIN, os.path.join(volume, "koreader", "plugins", "deskdash.koplugin"), "dir"),
        (SRC_CONFIG, os.path.join(volume, "koreader", "settings", "deskdash_config.json"), "file"),
    ]


def print_plan(volume, apply):
    print("Kindle volume:", volume)
    print("Mode:", "APPLY" if apply else "DRY-RUN (no write)")
    for src, dst, kind in plan(volume):
        if kind == "dir":
            count = sum(len(files) for _, _, files in os.walk(src))
            print("  dir  %s -> %s  (%d files, %s)" % (src, dst, count, sha256(os.path.join(src, "main.lua"))[:16]))
        else:
            print("  file %s -> %s  (%d bytes, %s)" % (src, dst, os.path.getsize(src), sha256(src)[:16]))
        print("       exists:", os.path.exists(dst))


def backup(volume):
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    dest = os.path.join(BACKUP_ROOT, stamp)
    os.makedirs(dest, exist_ok=True)
    saved = []
    settings = os.path.join(volume, "koreader", "settings")
    if os.path.isdir(settings):
        target = os.path.join(dest, "settings")
        os.makedirs(target, exist_ok=True)
        for name in os.listdir(settings):
            p = os.path.join(settings, name)
            if os.path.isfile(p) and name.endswith(".lua"):
                shutil.copy2(p, os.path.join(target, name))
                saved.append((p, os.path.join(target, name)))
    miu = os.path.join(volume, "documents", "MiuRead")
    if os.path.isdir(miu):
        target = os.path.join(dest, "MiuRead")
        shutil.copytree(miu, target, dirs_exist_ok=True)
        for root, _, files in os.walk(target):
            for f in files:
                rel = os.path.relpath(os.path.join(root, f), target)
                saved.append((os.path.join(miu, rel), os.path.join(root, f)))
    for src, dst in saved:
        if os.path.getsize(src) != os.path.getsize(dst):
            print("BACKUP FAILED: size mismatch", src, dst)
            return None
    print("Backup:", dest, "(%d files verified by size)" % len(saved))
    return dest


def apply(volume):
    for src, dst, kind in plan(volume):
        if kind == "dir":
            if os.path.exists(dst):
                print("REFUSE: target dir already exists:", dst)
                return False
            shutil.copytree(src, dst)
        else:
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
        print("Copied:", dst)
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--volume", help="mounted Kindle path, e.g. /Volumes/Kindle")
    ap.add_argument("--apply", action="store_true")
    args = ap.parse_args()

    volume = find_volume(args.volume)
    if not volume:
        print("Kindle not mounted or koreader/ not found. Plug in after exiting KOReader.")
        return 2

    print_plan(volume, args.apply)
    if not args.apply:
        print("\nDry-run only. Re-run with --apply to write.")
        return 0

    if not backup(volume):
        return 3
    if not apply(volume):
        return 4

    print("\nRunning independent verifier...")
    rc = subprocess.call([sys.executable, VERIFIER, "--volume", volume])
    return rc


if __name__ == "__main__":
    sys.exit(main())
