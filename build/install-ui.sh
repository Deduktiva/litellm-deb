#!/bin/bash
# Put the Admin UI into the venv and prepare it for a read-only /opt.
#
# If the litellm wheel already ships the UI export
# (litellm/proxy/_experimental/out, true up to 1.113.x), that one is kept;
# otherwise <ui-dir> (from build-ui.sh, built from the same version's git tag)
# is required and copied in.
#
# Then the export is restructured the way litellm does it at startup
# (<route>.html -> <route>/index.html, so extensionless routes like /ui/login
# resolve) and marked with .litellm_ui_ready — the marker upstream's Docker
# image writes — so litellm never tries to modify the packaged copy at runtime.
# The unit points LITELLM_UI_PATH at /var/lib/litellm/ui; litellm populates
# that writable copy from the packaged one on every start (needed for
# SERVER_ROOT_PATH rewrites).
# Usage: install-ui.sh <version> <venv-dir> [<ui-dir>]
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "usage: $0 <version> <venv-dir> [<ui-dir>]" >&2
    exit 2
fi
VERSION=$1
VENV=$2
UI_SRC=${3:-}

UI=$("$VENV/bin/python" -c 'import litellm, os; print(os.path.join(os.path.dirname(litellm.__file__), "proxy", "_experimental", "out"))')

if [ -f "$UI/index.html" ] && [ -d "$UI/_next" ]; then
    echo "litellm $VERSION wheel ships the UI, using it: $UI"
else
    [ -n "$UI_SRC" ] || {
        echo "litellm $VERSION wheel has no UI at $UI; pass the build-ui.sh output dir" >&2
        exit 1
    }
    [ -f "$UI_SRC/index.html" ] && [ -d "$UI_SRC/_next" ] \
        || { echo "not a UI export: $UI_SRC" >&2; exit 1; }
    built=$(cat "$UI_SRC/.litellm-deb-ui-version" 2>/dev/null || echo unknown)
    [ "$built" = "$VERSION" ] \
        || { echo "UI in $UI_SRC was built for $built, not $VERSION" >&2; exit 1; }
    rm -rf "$UI"
    cp -a "$UI_SRC" "$UI"
    rm -f "$UI/.litellm-deb-ui-version"
    echo "installed UI built from v$VERSION into $UI"
fi

# Same transformation as litellm.proxy.proxy_server._restructure_ui_html_files
# (not imported: importing proxy_server boots the whole proxy app).
"$VENV/bin/python" - "$UI" <<'PY'
import os, sys
root = sys.argv[1]
for cur, _, files in os.walk(root):
    rel = os.path.relpath(cur, root)
    if ("" if rel == "." else rel.split(os.sep)[0]) in {"_next", "litellm-asset-prefix"}:
        continue
    for name in files:
        if not name.endswith(".html") or name == "index.html":
            continue
        src = os.path.join(cur, name)
        dst_dir = os.path.splitext(src)[0]
        os.makedirs(dst_dir, exist_ok=True)
        os.replace(src, os.path.join(dst_dir, "index.html"))
PY
touch "$UI/.litellm_ui_ready"
[ -f "$UI/login/index.html" ] || { echo "UI has no login page after restructuring: $UI" >&2; exit 1; }
echo "UI ready: $UI ($(find "$UI" -type f | wc -l) files)"
