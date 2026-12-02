#!/bin/bash
# Install test: apt-install the built deb into a Debian 13 container booted
# with systemd, start the real litellm.service against a local PostgreSQL,
# and require readiness with the DB connected plus a DB write (key/generate).
# Catches what the unit-level smoke test cannot: missing runtime deps, a
# prisma client/CLI litellm cannot use, unit/env mistakes, crash loops.
#
# Needs docker on a host of the deb's architecture (no qemu/binfmt on GitHub
# runners) and network inside the container (apt resolves the Depends).
# Usage: test/install/run.sh <path/to/litellm_*.deb>
set -euo pipefail

if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then
    echo "usage: $0 <litellm deb>" >&2
    exit 2
fi
DEB=$1
HERE=$(cd "$(dirname "$0")" && pwd)
TESTS=$(dirname "$HERE")

case "$(dpkg-deb -f "$DEB" Architecture)" in
    amd64) platform=linux/amd64 ;;
    arm64) platform=linux/arm64 ;;
    *) echo "unsupported architecture in $DEB" >&2; exit 1 ;;
esac

image=litellm-deb-install-test
name=litellm-install-test-$$
docker build --platform "$platform" -t "$image" "$HERE"

cleanup() {
    rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "::group::journal (install test failed, rc=$rc)"
        docker exec "$name" journalctl --no-pager -o short-precise \
            -u litellm.service -u 'postgresql*' 2>&1 | tail -n 400 || true
        docker exec "$name" systemctl --no-pager --failed || true
        echo "::endgroup::"
    fi
    docker rm -f "$name" >/dev/null 2>&1 || true
    exit "$rc"
}
trap cleanup EXIT

# systemd as PID 1 in a container: privileged + private cgroup namespace on
# the host's cgroup v2 hierarchy, tmpfs /run.
docker run -d --name "$name" --platform "$platform" \
    --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock \
    "$image" >/dev/null

# wait for boot; "degraded" is fine (some units don't apply in a container)
state=
for _ in $(seq 60); do
    state=$(docker exec "$name" systemctl is-system-running 2>/dev/null || true)
    case "$state" in running|degraded) break ;; esac
    sleep 2
done
case "$state" in
    running|degraded) echo "systemd up: $state" ;;
    *) echo "systemd did not finish booting (state: ${state:-none})" >&2; exit 1 ;;
esac

# not /tmp: systemd mounts a tmpfs there at boot, hiding what docker cp
# writes to the container's root filesystem
docker exec "$name" mkdir -p /srv/install-test
docker cp "$DEB" "$name:/srv/install-test/$(basename "$DEB")"
docker cp "$TESTS/smoke/init.sql" "$name:/srv/install-test/init.sql"
docker cp "$HERE/inside.sh" "$name:/srv/install-test/inside.sh"
docker exec "$name" bash /srv/install-test/inside.sh "/srv/install-test/$(basename "$DEB")"
