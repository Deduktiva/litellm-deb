#!/bin/bash
# Build LiteLLM's Admin UI (the Next.js static export served at /ui) from the
# upstream git tag of <version>.
#
# Needed because the PyPI wheels stopped shipping the export from 1.114.0 on
# (litellm/proxy/_experimental/out is missing; 1.113.x still had it, see
# https://github.com/BerriAI/litellm/issues/59341). Upstream's Docker image
# builds the UI from litellm/ui/litellm-dashboard in a separate node stage;
# this does the same. The output is architecture-independent, so CI builds
# it once and install-ui.sh drops it into each arch's venv.
#
# Needs network (git tag + npm registry; build-time only, like
# generate-prisma.sh), git, and node/npm new enough for the dashboard's
# package.json "engines" (node >= 24 for 1.114) — Debian 13's nodejs is too
# old, so CI runs this in a node image.
# Usage: build-ui.sh <version> <out-dir>
set -euo pipefail

if [ "$#" -ne 2 ]; then
    echo "usage: $0 <version> <out-dir>" >&2
    exit 2
fi
VERSION=$1
OUT=$2
REPO=${LITELLM_GIT_URL:-https://github.com/BerriAI/litellm}

for t in git node npm; do
    command -v "$t" >/dev/null || { echo "build-ui.sh needs $t on PATH" >&2; exit 1; }
done

SRC=$(mktemp -d)
trap 'rm -rf "$SRC"' EXIT

# Only the dashboard subtree of the tag: the full repo is large.
git clone --quiet --depth 1 --branch "v${VERSION}" --filter=blob:none --sparse \
    -c advice.detachedHead=false "$REPO" "$SRC/litellm"
git -C "$SRC/litellm" sparse-checkout set litellm/ui/litellm-dashboard
DASH=$SRC/litellm/litellm/ui/litellm-dashboard
[ -f "$DASH/package-lock.json" ] || { echo "no dashboard in tag v${VERSION}" >&2; exit 1; }

# Fail early with a clear message instead of deep inside next build.
required=$(node -p "require('$DASH/package.json').engines?.node ?? ''")
echo "node $(node --version), dashboard requires node ${required:-(any)}"
node -e '
    const [maj, min] = process.versions.node.split(".").map(Number);
    const m = (process.argv[1] || "").match(/>=\s*(\d+)(?:\.(\d+))?/);
    if (m && (maj < +m[1] || (maj === +m[1] && min < +(m[2] || 0)))) {
        console.error("node " + process.versions.node + " too old for " + process.argv[1]);
        process.exit(1);
    }' "$required"

(
    cd "$DASH"
    npm ci --no-audit --no-fund
    NEXT_TELEMETRY_DISABLED=1 npm run build
)
[ -f "$DASH/out/index.html" ] && [ -d "$DASH/out/_next" ] \
    || { echo "UI build produced no static export in $DASH/out" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$(dirname "$OUT")"
cp -a "$DASH/out" "$OUT"
echo "$VERSION" > "$OUT/.litellm-deb-ui-version"
echo "UI built: $OUT ($(du -sh "$OUT" | cut -f1))"
