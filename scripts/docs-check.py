#!/usr/bin/env python3
"""Two checks on the Markdown, both for failures that are invisible in an editor.

1. Code fences. A section pasted into the middle of a fenced block reads fine as
   text and renders as one long code block on GitHub. docs/cloud.md shipped that
   way from 2026-08-22 to 2026-11-15, with four headings and the whole teardown
   sequence swallowed, and nothing noticed.
2. Relative links. A renamed file breaks every link to it without an error.

Stdlib only, offline, and it reads files rather than rendering them, so it runs
in `make test` and in CI with nothing to install.
"""
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
FENCE = re.compile(r"^\s{0,3}(`{3,}|~{3,})(.*)$")
HEADING = re.compile(r"^#{2,6} \S")
LINK = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
INLINE_CODE = re.compile(r"`[^`]*`")


def markdown_files():
    out = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "--cached", "--others",
         "--exclude-standard", "*.md"],
        capture_output=True, text=True, check=True,
    ).stdout.split()
    return [ROOT / p for p in out if (ROOT / p).exists()]


def check(path):
    problems = []
    inside, marker, opened_at = False, None, 0
    for n, line in enumerate(path.read_text().split("\n"), 1):
        m = FENCE.match(line)
        if m:
            ticks, info = m.group(1), m.group(2).strip()
            if not inside:
                inside, marker, opened_at = True, ticks[0] * 3, n
            elif ticks.startswith(marker) and not info:
                inside = False
            # a fence with an info string cannot close a block. That is the bug:
            # the next ```bash is swallowed as content and the block runs on.
            continue
        if inside:
            # a single-# line is a shell comment and is fine. ## and deeper is
            # prose that ended up inside the block.
            if HEADING.match(line):
                problems.append(f"{n}: heading inside the code block opened at line {opened_at}: {line.strip()[:60]}")
            continue
        for target in LINK.findall(INLINE_CODE.sub("", line)):
            if re.match(r"^(https?:|mailto:|#)", target):
                continue
            dest = (path.parent / target.split("#", 1)[0]).resolve()
            if not dest.exists():
                problems.append(f"{n}: broken link: {target}")
    if inside:
        problems.append(f"{opened_at}: code block opened here is never closed")
    return problems


def main():
    files = markdown_files()
    bad = 0
    for path in files:
        for problem in check(path):
            print(f"{path.relative_to(ROOT)}:{problem}", file=sys.stderr)
            bad += 1
    if bad:
        print(f"docs          {bad} problem(s) in {len(files)} markdown files", file=sys.stderr)
        return 1
    print(f"docs          ok ({len(files)} markdown files: fences balanced, relative links resolve)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
