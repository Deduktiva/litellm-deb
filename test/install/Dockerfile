# Debian 13 with systemd as PID 1, so the install test runs the shipped
# litellm.service exactly as on a real host (postinst's deb-systemd-invoke,
# User=, Environment=, EnvironmentFile=, WorkingDirectory=, ExecStart=).
# Only the boot/test scaffolding is preinstalled: the deb's own Depends
# (python3, python3.13, systemd, nodejs) are resolved by `apt-get install
# ./litellm_*.deb` at test time.
FROM debian:trixie

ENV container=docker
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
       systemd systemd-sysv dbus postgresql curl ca-certificates \
    && rm -f /usr/sbin/policy-rc.d \
    && systemctl mask getty.target console-getty.service \
       systemd-logind.service systemd-remount-fs.service \
    && rm -rf /var/lib/apt/lists/*

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
