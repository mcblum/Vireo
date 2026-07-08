#!/usr/bin/env python3
"""Extract one version's entry from ReleaseNotes.swift as Markdown — the GitLab
release description (gitlab-release.sh). ReleaseNotes.swift stays the single
source of truth: the in-app What's New window and the public releases page
render the same words.

Usage: release-notes-md.py <version> [path-to-ReleaseNotes.swift]
"""
import re
import sys


def unescape(s: str) -> str:
    """Swift string escapes → text: \\u{2014} em dashes, quotes, backslashes."""
    s = re.sub(r"\\u\{([0-9A-Fa-f]+)\}", lambda m: chr(int(m.group(1), 16)), s)
    return s.replace('\\"', '"').replace("\\\\", "\\")


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: release-notes-md.py <version> [ReleaseNotes.swift]", file=sys.stderr)
        return 2
    version = sys.argv[1]
    path = sys.argv[2] if len(sys.argv) > 2 else "Vireo/Features/WhatsNew/ReleaseNotes.swift"
    src = open(path, encoding="utf-8").read()

    entry = re.search(
        r'version:\s*"%s".*?headline:\s*"((?:[^"\\]|\\.)*)".*?changes:\s*\[(.*?)\]\)'
        % re.escape(version),
        src,
        re.S,
    )
    if not entry:
        print(f"no ReleaseNotes entry for {version}", file=sys.stderr)
        return 1

    headline = unescape(entry.group(1))
    changes = [unescape(c) for c in re.findall(r'"((?:[^"\\]|\\.)*)"', entry.group(2))]

    print(f"### {headline}\n")
    for change in changes:
        print(f"- {change}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
