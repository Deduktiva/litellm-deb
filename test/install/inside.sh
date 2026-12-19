#!/bin/bash
# Runs inside the systemd container started by run.sh, as root.
# Usage: inside.sh <deb>
set -euo pipefail
DEB=$1
URL=http://127.0.0.1:4000
MASTER_KEY=sk-install-test-master-key

# Poll $1 until curl gets a 2xx and the body matches the ERE $2, or the
# service dies / $3 seconds pass.
wait_for() {
    local path=$1 pattern=$2 timeout=$3 body=
    for _ in $(seq "$timeout"); do
        body=$(curl -fsS --max-time 5 "$URL$path" 2>/dev/null || true)
        if [ -n "$body" ] && grep -qE "$pattern" <<< "$body"; then
            echo "$path: $body"
            return 0
        fi
        # Restart=on-failure keeps a crash-looping unit "active", so look
        # at the restart counter too
        if systemctl is-failed --quiet litellm.service \
            || [ "$(systemctl show -P NRestarts litellm.service)" != 0 ]; then
            echo "litellm.service failed/restarted while waiting for $path" >&2
            return 1
        fi
        sleep 1
    done
    echo "timeout waiting for $path to match $pattern (last body: ${body:-none})" >&2
    return 1
}

# No restarts allowed: Restart=on-failure would otherwise hide a crash loop
# that eventually comes up.
assert_no_restarts() {
    local n
    n=$(systemctl show -P NRestarts litellm.service)
    [ "$n" = 0 ] || { echo "litellm.service restarted $n times" >&2; return 1; }
}

# The Admin UI must be served from the deb (the PyPI wheels of >= 1.114 ship
# none): the dashboard page, an extensionless route, and a JS asset it
# references, all under the root path $1 ("" = /).
check_ui() {
    local prefix=$1 index asset
    index=$(curl -fsS --max-time 30 "$URL$prefix/ui/") \
        || { echo "$prefix/ui/ not served" >&2; return 1; }
    grep -q '<title>LiteLLM Dashboard' <<< "$index" \
        || { echo "$prefix/ui/ is not the dashboard: ${index:0:300}" >&2; return 1; }
    curl -fsS --max-time 30 -o /dev/null "$URL$prefix/ui/login/" \
        || { echo "$prefix/ui/login/ not served" >&2; return 1; }
    asset=$(grep -oE 'src="[^"]*/_next/static/[^"]*\.js"' <<< "$index" | head -n 1 \
        | sed -E 's/^src="//; s/"$//')
    # with a root path, litellm must have rewritten the asset prefix in its
    # writable copy (fails if the copy is read-only or missing)
    case "$asset" in
        "${prefix:-/litellm-asset-prefix}"/_next/*) ;;
        *) echo "UI asset '$asset' not under ${prefix:-/litellm-asset-prefix}/_next" >&2; return 1 ;;
    esac
    curl -fsS --max-time 30 -o /dev/null "$URL$asset" \
        || { echo "UI asset $asset not served" >&2; return 1; }
    echo "UI ok at $prefix/ui/ ($asset)"
}

echo "== install via apt (resolves Depends from the archive)"
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$DEB"
dpkg -V litellm
litellm --version
systemctl is-enabled litellm.service

echo "== conffiles with secrets are not world-readable"
[ "$(stat -c '%a %U %G' /etc/litellm/litellm.env)" = "600 root root" ]
[ "$(stat -c '%a %U %G' /etc/litellm/config.yaml)" = "640 root litellm" ]
# venv metadata points at the install location, not the build dir
grep -q '^ *export VIRTUAL_ENV=/opt/litellm/venv$' /opt/litellm/venv/bin/activate

echo "== fresh install, no master key: enabled but not started"
if systemctl is-active --quiet litellm.service; then
    echo "postinst started litellm.service without a master key" >&2; exit 1
fi
assert_no_restarts

echo "== set master key, reinstall: postinst starts the unit (default config, no DB)"
echo "LITELLM_MASTER_KEY=$MASTER_KEY" >> /etc/litellm/litellm.env
DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall "$DEB"
systemctl is-active litellm.service
wait_for /health/liveliness . 180
wait_for /health/readiness '"db": ?"Not connected"' 60
assert_no_restarts

echo "== Admin UI"
check_ui ""

echo "== an admin's disable survives a package upgrade/reinstall"
systemctl disable --now litellm.service
DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall "$DEB"
if systemctl is-enabled --quiet litellm.service || systemctl is-active --quiet litellm.service; then
    echo "postinst re-enabled or restarted a disabled litellm.service" >&2; exit 1
fi
[ "$(stat -c '%a' /etc/litellm/litellm.env)" = 600 ]
systemctl enable --now litellm.service
wait_for /health/liveliness . 180

echo "== Admin UI behind SERVER_ROOT_PATH (rewritten copy in /var/lib/litellm)"
mkdir -p /etc/systemd/system/litellm.service.d
printf '[Service]\nEnvironment=SERVER_ROOT_PATH=/litellm\n' \
    > /etc/systemd/system/litellm.service.d/root-path.conf
systemctl daemon-reload
systemctl restart litellm.service
wait_for /litellm/health/liveliness . 180
check_ui /litellm
assert_no_restarts
rm /etc/systemd/system/litellm.service.d/root-path.conf
systemctl daemon-reload

echo "== /opt/litellm is package content, the service writes only to /var/lib/litellm"
bad=$(find /opt/litellm ! -user root -print -quit)
[ -z "$bad" ] || { echo "not root-owned: $bad" >&2; exit 1; }
untracked=$(comm -23 <(find /opt/litellm -type f | sort) <(dpkg -L litellm | sort))
[ -z "$untracked" ] || { echo "files in /opt/litellm not shipped by the deb:" >&2; head -n 20 <<< "$untracked" >&2; exit 1; }
dpkg -V litellm
[ "$(getent passwd litellm | cut -d: -f6)" = /var/lib/litellm ]
[ "$(stat -c %U /var/lib/litellm/ui)" = litellm ]

echo "== PostgreSQL"
for _ in $(seq 60); do pg_isready -q -h 127.0.0.1 && break; sleep 1; done
pg_isready -h 127.0.0.1
su -s /bin/sh postgres -c "psql -v ON_ERROR_STOP=1 -f /srv/install-test/init.sql"

echo "== configure the DB the way an admin would, restart the unit"
echo "DATABASE_URL=postgresql://litellm:litellm@127.0.0.1:5432/litellm" >> /etc/litellm/litellm.env
systemctl restart litellm.service
# startup runs the prisma migrations against the empty DB: give it time
wait_for /health/readiness '"db": ?"connected"' 600
assert_no_restarts

# litellm_proxy_extras ran its migrations from the writable copy
ls /var/lib/litellm/migrations/migrations/*/migration.sql >/dev/null

echo "== DB write + read back through the proxy"
resp=$(curl -fsS --max-time 60 "$URL/key/generate" \
    -H "Authorization: Bearer $MASTER_KEY" -H 'Content-Type: application/json' \
    -d '{"key_alias": "install-test", "duration": "1h"}')
key=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])' <<< "$resp")
[[ "$key" == sk-* ]] || { echo "unexpected /key/generate response: $resp" >&2; exit 1; }
info=$(curl -fsS --max-time 30 "$URL/key/info?key=$key" -H "Authorization: Bearer $MASTER_KEY")
python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["info"]["key_alias"] == "install-test", d' <<< "$info"
# and it really landed in Postgres
n=$(su -s /bin/sh postgres -c \
    "psql -d litellm -tAc \"SELECT count(*) FROM \\\"LiteLLM_VerificationToken\\\" WHERE key_alias = 'install-test'\"")
[ "$n" = 1 ] || { echo "expected 1 token row in Postgres, got $n" >&2; exit 1; }

# the generated key authenticates against the DB-backed auth path
curl -fsS --max-time 30 "$URL/v1/models" -H "Authorization: Bearer $key" >/dev/null

echo "== import errors / UI problems in the journal"
# (the prisma.builder breakage surfaced as a ModuleNotFoundError)
if journalctl --no-pager -u litellm.service | grep -E 'ModuleNotFoundError|ImportError'; then
    echo "litellm logged an import error" >&2
    exit 1
fi
# "Packaged UI ... invalid or incomplete", "Cannot apply server_root_path
# replacements ... not writable", "Cannot restructure UI", "Failed to populate UI"
if journalctl --no-pager -u litellm.service \
    | grep -E 'UI .*(invalid or incomplete|not writable)|Cannot (apply server_root_path|restructure UI)|Failed to populate UI'; then
    echo "litellm logged an Admin UI problem" >&2
    exit 1
fi
assert_no_restarts

echo "== still nothing written to /opt/litellm after migrations + DB traffic"
untracked=$(comm -23 <(find /opt/litellm -type f | sort) <(dpkg -L litellm | sort))
[ -z "$untracked" ] || { echo "files in /opt/litellm not shipped by the deb:" >&2; head -n 20 <<< "$untracked" >&2; exit 1; }
dpkg -V litellm

echo "== purge"
DEBIAN_FRONTEND=noninteractive apt-get purge -y litellm
if systemctl is-active --quiet litellm.service; then
    echo "litellm.service still active after purge" >&2; exit 1
fi
for d in /opt/litellm /etc/litellm /var/lib/litellm; do
    [ ! -e "$d" ] || { echo "$d left behind after purge" >&2; ls -la "$d"; exit 1; }
done
if dpkg-statoverride --list | grep litellm; then
    echo "statoverrides left behind after purge" >&2; exit 1
fi
! getent passwd litellm >/dev/null || { echo "litellm user left behind after purge" >&2; exit 1; }
[ ! -e /var/lib/systemd/deb-systemd-helper-enabled/litellm.service.dsh-also ] \
    || { echo "deb-systemd-helper state left behind after purge" >&2; exit 1; }

echo "install test ok ($(dpkg --print-architecture))"
