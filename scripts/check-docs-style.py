#!/usr/bin/env python3
"""Repository style checker.

Enforces three rules across Markdown, comments, and scripts:
1. No em dashes (U+2014) or en dashes (U+2013).
2. No banned AI-slop filler words or phrases.
3. UTF-8 clean text.
"""

from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent

CHECK_EXTENSIONS = {".md", ".mmd", ".sh", ".tf", ".yaml", ".yml", ".go"}
SKIP_DIRS = {".git", ".terraform", "rendered", "vendor"}
SKIP_FILES = {"LICENSE", "check-docs-style.py"}

BANNED_CHARS = {
    "\u2014": "em dash",
    "\u2013": "en dash",
}

BANNED_PATTERNS = [
    r"\bdelve\b",
    r"\btapestry\b",
    r"\bseamless(ly)?\b",
    r"\bleverag(e|es|ed|ing)\b",
    r"\brobust\b",
    r"\bcutting[- ]edge\b",
    r"\bempower(s|ed|ing)?\b",
    r"\bunlock(s|ed|ing)?\b",
    r"\bgame[- ]changer\b",
    r"\bcomprehensive\b",
    r"\bdeep dive\b",
    r"\bdive deep\b",
    r"\bembark\b",
    r"\bholistic\b",
    r"\brevolutioniz(e|es|ed|ing)\b",
    r"\bstreamlin(e|es|ed|ing)\b",
    r"\belevat(e|es|ed|ing)\b",
    r"\bharness(es|ed|ing)?\b",
    r"\bpivotal\b",
    r"\bparamount\b",
    r"\bever[- ]evolving\b",
    r"\bsupercharg(e|es|ed|ing)\b",
    r"\beffortless(ly)?\b",
    r"\bstate[- ]of[- ]the[- ]art\b",
    r"\bbest[- ]in[- ]class\b",
    r"\bunleash(es|ed|ing)?\b",
    r"\bat its core\b",
    r"\bin today'?s world\b",
    r"\bit is worth noting\b",
]

COMPILED_PATTERNS = [re.compile(p, re.IGNORECASE) for p in BANNED_PATTERNS]


def should_check(path: Path) -> bool:
    if any(part in SKIP_DIRS for part in path.parts):
        return False
    if path.name in SKIP_FILES:
        return False
    if path.name == "Makefile":
        return True
    return path.suffix in CHECK_EXTENSIONS


def main() -> int:
    errors: list[str] = []
    checked = 0

    for path in sorted(ROOT.rglob("*")):
        if not path.is_file() or not should_check(path):
            continue
        checked += 1
        rel = path.relative_to(ROOT)
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError as exc:
            errors.append(f"{rel}: invalid UTF-8 ({exc})")
            continue

        is_go = path.suffix == ".go"
        for lineno, line in enumerate(text.splitlines(), start=1):
            for ch, label in BANNED_CHARS.items():
                if ch in line:
                    errors.append(f"{rel}:{lineno}: found forbidden {label}")
            if is_go and not line.lstrip().startswith("//"):
                continue
            for pattern in COMPILED_PATTERNS:
                match = pattern.search(line)
                if match:
                    errors.append(
                        f"{rel}:{lineno}: found banned style phrase '{match.group(0)}'"
                    )

    if errors:
        print(f"Style check FAILED ({len(errors)} issue(s) across {checked} files):", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(f"[PASS] Style check passed across {checked} files (0 em/en dashes, 0 banned phrases).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
