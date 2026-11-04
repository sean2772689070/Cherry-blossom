#!/usr/bin/env python3
"""Check Git index contents without printing sensitive matches."""
import argparse
from pathlib import PurePosixPath, Path
import re
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args])


def excluded(path):
    parts = PurePosixPath(path).parts
    name = parts[-1]
    return (
        any(p in {".local", ".ssh", ".aws", ".dsh", "credentials", "secrets", "__pycache__", "node_modules", ".build", "build", "dist", "xcuserdata"} for p in parts)
        or parts[0] in {"design-demos", "experiments"}
        or any(p.startswith("tinycast-backup-") for p in parts)
        or name in {".DS_Store", "auth-token", "local-paths.json", "design-qa.md", "Tinycast功能完善说明.md", "Tinycast快捷键说明.md"}
        or path == "docs/tool-integration/PARITY.md"
        or (name.startswith(".env") and name != ".env.example")
        or name.endswith((".pem", ".key", ".p12", ".pfx", ".keychain", ".keychain-db", ".mobileprovision", ".provisionprofile", ".pyc"))
    )


RULES = {
    "private key": re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----"),
    "GitHub credential": re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})"),
    "API credential": re.compile(r"\b(?:sk-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{30,})"),
    "user home path": re.compile(r"/Users/[A-Za-z0-9._-]+"),
    "temporary user path": re.compile(r"/var/folders/[A-Za-z0-9_]+/"),
    "personal email": re.compile(r"[\w.+-]+@(?:qq\.com|gmail\.com|icloud\.com|outlook\.com)\b"),
}
VOLUME = re.compile(r"(?<!/System)/Volumes/([A-Za-z0-9_-]+)")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tracked", action="store_true", help="check the entire Git index")
    parser.add_argument("--worktree", action="store_true", help="check current tracked and unignored new files, including uncommitted edits")
    args = parser.parse_args()
    raw = git("ls-files", "--cached", "--others", "--exclude-standard", "-z") if args.worktree else git("ls-files", "-z") if args.tracked else git("diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z")
    paths = sorted({p.decode("utf-8", "surrogateescape") for p in raw.split(b"\0") if p})
    if args.worktree:
        paths = [p for p in paths if Path(p).is_file()]
    failures = []
    for path in paths:
        if excluded(path):
            failures.append((path, "excluded local/private file"))
            continue
        data = Path(path).read_bytes() if args.worktree else git("show", ":" + path)
        if data[:4] in {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\x7fELF"}:
            failures.append((path, "compiled executable"))
        if b"\0" in data:
            continue
        text = data.decode("utf-8", "replace")
        # Upstream sources legitimately contain public author contact details.
        rules = RULES if not path.startswith("vendor/") else {k: v for k, v in RULES.items() if k not in {"personal email", "user home path", "temporary user path"}}
        for label, rule in rules.items():
            if rule.search(text):
                failures.append((path, label))
        if not path.startswith("vendor/") and any(m.group(1) not in {"ExternalDrive", "Fixture"} for m in VOLUME.finditer(text)):
            failures.append((path, "machine-specific volume path"))
    for path, reason in failures:
        print(f"BLOCKED: {path}: {reason}", file=sys.stderr)
    print(f"Publication check: {len(paths)} files, {len(failures)} findings.")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
