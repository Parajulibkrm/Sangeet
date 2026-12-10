#!/usr/bin/env bash
set -euo pipefail

# Updates Casks/sangeet.rb with the version and SHA-256 of the built DMG.
# Usage:
#   ./Scripts/update-cask.sh                      # reads version.env and dist/Sangeet-<ver>.dmg
#   ./Scripts/update-cask.sh 0.5.0 <sha256>       # sets explicit version and sha256

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CASK_PATH="$ROOT_DIR/Casks/sangeet.rb"

MARKETING_VERSION=""
if [[ -f "$ROOT_DIR/version.env" ]]; then
    # shellcheck disable=SC1091
    set -a
    # shellcheck disable=SC1090
    source "$ROOT_DIR/version.env"
    set +a
fi

VERSION="${1:-${MARKETING_VERSION:-}}"
if [[ -z "$VERSION" ]]; then
    echo "Error: version not provided and MARKETING_VERSION not set in version.env" >&2
    exit 1
fi

SHA256="${2:-}"
if [[ -z "$SHA256" ]]; then
    DMG_PATH="$ROOT_DIR/dist/Sangeet-${VERSION}.dmg"
    if [[ ! -f "$DMG_PATH" ]]; then
        echo "Error: $DMG_PATH not found. Run ./Scripts/build-dmg.sh first or pass SHA-256 explicitly." >&2
        exit 1
    fi
    SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
fi

if [[ ! "$SHA256" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "Error: invalid SHA-256 checksum: $SHA256" >&2
    exit 1
fi

/usr/bin/python3 - "$CASK_PATH" "$VERSION" "$SHA256" <<'PY'
import re
import sys
from pathlib import Path

cask_path = Path(sys.argv[1])
version = sys.argv[2]
sha256 = sys.argv[3].lower()

content = cask_path.read_text(encoding="utf-8")
updated, n_ver = re.subn(r'^(\s*version\s+)"[^"]+"', rf'\1"{version}"', content, count=1, flags=re.M)
updated, n_sha = re.subn(r'^(\s*sha256\s+)(?:"[0-9a-fA-F]{64}"|:no_check)', rf'\1"{sha256}"', updated, count=1, flags=re.M)

if n_ver != 1 or n_sha != 1:
    sys.stderr.write(f"Error: failed to update Casks/sangeet.rb (version matches={n_ver}, sha256 matches={n_sha})\n")
    sys.exit(1)

cask_path.write_text(updated, encoding="utf-8")
print(f"Updated {cask_path}: version={version}, sha256={sha256}")
PY
