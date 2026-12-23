#!/usr/bin/env python3
"""Cross-check Library frontmatter with an independent YAML parser.

PyYAML is a DEV-TEST dependency only (never bundled). Every .md under the
given library root must have a `---`-delimited frontmatter block that
yaml.safe_load parses into a dict. Any failure → exit non-zero.

Usage: check_frontmatter.py <library-root>
"""
import os
import sys

import yaml


def check(root: str) -> int:
    if not os.path.isdir(root):
        print(f"check_frontmatter: no such directory {root}")
        return 1
    n = bad = 0
    for dirpath, _, files in os.walk(root):
        for f in files:
            if not f.endswith(".md"):
                continue
            n += 1
            path = os.path.join(dirpath, f)
            with open(path, encoding="utf-8") as fh:
                text = fh.read()
            if not text.startswith("---\n") and not text.startswith("---\r\n"):
                print(f"FAIL no frontmatter: {path}")
                bad += 1
                continue
            nl = "\r\n" if text.startswith("---\r\n") else "\n"
            body = text[4:]
            lines = body.split(nl)
            try:
                close = lines.index("---")
            except ValueError:
                print(f"FAIL unterminated frontmatter: {path}")
                bad += 1
                continue
            fm_text = nl.join(lines[:close])
            try:
                data = yaml.safe_load(fm_text)
            except yaml.YAMLError as e:
                print(f"FAIL yaml: {path}: {e}")
                bad += 1
                continue
            if data is not None and not isinstance(data, dict):
                print(f"FAIL not a mapping: {path}")
                bad += 1
    print(f"check_frontmatter: {n} file(s), {bad} bad")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(check(sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/NotchDropLibrary")))