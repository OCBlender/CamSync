#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: scripts/set_owner.sh <github-owner> [copyright-holder]

Replaces __GITHUB_OWNER__ and __COPYRIGHT_HOLDER__ across the repository
(excluding .git, .build*, .venv, dist, build, assets, and this script).

Example:
  scripts/set_owner.sh alice "Alice Smith"
EOF
}

if [ $# -lt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
    usage
    exit 1
fi

OWNER="$1"
HOLDER="${2:-$OWNER}"

if ! [[ "$OWNER" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ ]]; then
    echo "Error: invalid GitHub owner '$OWNER'." >&2
    exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

python3 - "$REPO_ROOT" "$OWNER" "$HOLDER" <<'PY'
import os
import sys
from pathlib import Path

root = Path(sys.argv[1])
owner = sys.argv[2]
holder = sys.argv[3]

skip_dirs = {".git", ".venv", "dist", "build", "assets", ".swiftpm"}
skip_files = {Path("scripts/set_owner.sh")}

changed = []
for dirpath, dirnames, filenames in os.walk(root):
    rel_dir = Path(dirpath).relative_to(root)
    dirnames[:] = [
        d for d in dirnames
        if d not in skip_dirs and not d.startswith(".build")
    ]
    for fn in filenames:
        p = Path(dirpath) / fn
        rel = p.relative_to(root)
        if rel in skip_files:
            continue
        try:
            raw = p.read_bytes()
        except OSError:
            continue
        if b"\x00" in raw:
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        new_text = text.replace("__GITHUB_OWNER__", owner).replace("__COPYRIGHT_HOLDER__", holder)
        if new_text != text:
            p.write_text(new_text, encoding="utf-8")
            changed.append(str(rel))

print(f"Replaced __GITHUB_OWNER__ -> {owner!r}, __COPYRIGHT_HOLDER__ -> {holder!r}")
print(f"Updated {len(changed)} file(s):")
for f in sorted(changed):
    print(f"  - {f}")
PY
