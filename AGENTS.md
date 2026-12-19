# litellm-deb — agent instructions

## Purpose

Builds Debian packages of the latest LiteLLM from PyPI for Debian 13 (trixie) on amd64 (primary
target: a Debian 13 VM running the proxy against the DGX Spark's vLLM over the network) and
arm64, and publishes them weekly as GitHub Releases and a signed apt repository on GitHub Pages.

## Build, test, run

- Syntax: `bash -n build/*.sh` and `sh -n build/postinst build/prerm build/postrm`.
- One deb: `build/download-wheels.sh <version> <arch> build/wheels-<arch>` (needs
  `python3-pip` on Python 3.13 — pip evaluates dependency markers such as
  `python_full_version >= "3.13"` against the interpreter running it, not
  `--python-version`, so the script refuses any other version; CI runs it
  in a `debian:trixie` container), then `build/make-venv.sh <version> <wheels-dir> <venv-dir>`
  (needs Debian 13's `python3-venv` — the interpreter must be the target's
  3.13), then `build/generate-prisma.sh <venv-dir>` (needs `nodejs`+`npm` and
  network; bakes the generated Prisma client into the venv and the query
  engine binaries into `/opt/litellm/prisma/binaries`), then
  `build/install-ui.sh <version> <venv-dir> <ui-dir>` (UI from
  `build/build-ui.sh`, see below), then
  `build/build-deb.sh <version> <arch> <venv-dir> dist`.
- Current build (2026-11-14): the deb ships a **complete venv** at
  `/opt/litellm/venv` (litellm[proxy,extra_proxy,saml,healthcheck] + all deps; pip removed again after the
  offline install) plus the Prisma engine binaries at `/opt/litellm/prisma/binaries`.
  `Depends:` is `python3, python3.13, systemd, nodejs`; `ExecStart` runs the
  venv entry point directly. No pipx, no PyPI access at install time, all
  venv files dpkg-tracked (`/var/lib/dpkg/info/litellm.list`, `dpkg -V`
  works). CI assembles each deb inside a `debian:trixie` container on a
  native runner of that architecture (arm64 on `ubuntu-24.04-arm`, amd64 on
  `ubuntu-24.04`) and smoke-tests it with a real `dpkg -i` in a fresh trixie
  container. GitHub runners have no qemu/binfmt: a cross-arch container dies
  with "exec format error", so never run an arm64 container on an amd64
  runner (or vice versa).
- The deb also ships the **generated Prisma client** (baked into the venv's
  `prisma` package by `prisma generate`, like LiteLLM's Docker image does at
  image build time) and the engine/CLI binaries at
  `/opt/litellm/prisma/binaries` (`Depends:` includes `nodejs`: the Node prisma
  CLI serves the startup migration diff). The generated client embeds the
  binary dir as an absolute path, so it must be generated with
  `PRISMA_BINARY_CACHE_DIR` at the final install location — never run
  `prisma generate` with a different value and then build the deb.
  The unit must also set `PRISMA_CLI_PATH` to the shipped
  `node_modules/.bin/prisma` shim: `litellm_proxy_extras` in offline mode
  looks at `$PRISMA_CLI_PATH`, then a hardcoded `/app/.cache/...` (their
  Docker layout), then bare `prisma` on `PATH` (systemd's default PATH does
  not include the venv) — without it the startup migration diff warns and
  fails.
- prisma is pinned from upstream, not hardcoded: `download-wheels.sh` reads
  `[dependency-groups].proxy-dev` from the pyproject.toml in the litellm sdist
  of the same version on PyPI (sha256-checked) and writes the pins named in
  `UPSTREAM_PINS` (default `prisma`; `*` = whole group) to
  `<wheels-dir>/constraints.txt`, which `make-venv.sh` requires. litellm's
  metadata allows `prisma<1.0`, but its code imports `prisma.builder`, which
  only prisma <= 0.12 generates. `generate-prisma.sh` resolves every `prisma`
  import in litellm's sources and fails the build on a mismatch; don't drop
  that check.
- Admin UI: litellm's PyPI wheels stopped shipping the Next.js export
  (`litellm/proxy/_experimental/out`) with 1.114.0 (BerriAI/litellm#59341).
  The `ui` CI job runs `build/build-ui.sh <version> <out-dir>` in a
  `node:24-trixie` container (Debian 13's nodejs is below the dashboard's
  `engines`), building `litellm/ui/litellm-dashboard` from the `v<version>`
  git tag; the output is arch-independent and shared by both build legs.
  `build/install-ui.sh <version> <venv> [<ui-dir>]` (after
  `generate-prisma.sh`) keeps the wheel's UI if it has one, else copies the
  built one in, then pre-restructures it and writes `.litellm_ui_ready`.
  `build-deb.sh` refuses a venv without that marker.
- `/opt/litellm` is root-owned package content; the service writes only to
  `StateDirectory=litellm` (`/var/lib/litellm`, also the user's home). The unit
  sets `LITELLM_UI_PATH=/var/lib/litellm/ui` and wipes it in `ExecStartPre`, so
  litellm copies the packaged UI there on each start and can apply
  `SERVER_ROOT_PATH` rewrites. `LITELLM_MIGRATION_DIR=/var/lib/litellm/migrations`
  (persistent) keeps a DB baseline (`0_init`) out of `litellm_proxy_extras`. `build-deb.sh` ships checked-hash `.pyc` files
  (the read-only venv otherwise costs ~10 s per start). postinst migrates old
  installs (home `/opt/litellm`, everything chowned to litellm). The install
  test checks `/ui`, `SERVER_ROOT_PATH`, and that nothing under `/opt/litellm`
  is untracked or non-root after the service ran.
- The manylinux tag list in `download-wheels.sh` is deliberate and capped at
  `manylinux_2_41` (trixie's glibc 2.41): pip's `--platform` does not expand
  tags downward, and a dep tagged above 2_41 must fail the build instead of
  shipping an unusable wheel. The venv is not forward-compatible with a
  Debian that ships python 3.14+ — rebuild then.
- litellm (>= 1.112) refuses to start without a master key. postinst always
  enables the unit but only (re)starts it when `LITELLM_MASTER_KEY` is set in
  `litellm.env`, `general_settings.master_key` in `config.yaml`, or a drop-in
  `Environment=`; otherwise it prints how to set one. No key is generated.
  Never edit `litellm.env` (a conffile) from maintainer scripts.
- Unit enable state follows `dh_installsystemd`: postinst enables via
  `deb-systemd-helper` only if `was-enabled` (first install or still enabled),
  also without a running systemd (image builds); prerm only stops; postrm
  masks on remove and `purge`s/unmasks on purge. Never call `enable`
  unconditionally: it undoes an admin's `systemctl disable` on every upgrade.
- Secret-bearing conffiles get modes via `dpkg-statoverride` in postinst
  (only if none exists): `litellm.env` 0600 root:root (systemd reads it as
  root), `config.yaml` 0640 root:litellm. postrm purge removes the overrides
  **before** `userdel` (dpkg errors out on an override naming a missing
  group); the user is deleted on purge only.
- `build-deb.sh` writes `Installed-Size` (dpkg-deb does not) and rewrites the
  build venv path in `bin/activate*` and `pyvenv.cfg`.
- Install test: `test/install/run.sh <deb>` (CI runs it after the smoke
  test, both arches) boots a `debian:trixie` container with systemd as PID 1
  (`--privileged --cgroupns=private`), `apt-get install`s the deb, checks the
  unit is not started without a key, adds `LITELLM_MASTER_KEY`, reinstalls
  (postinst must start it), then adds `DATABASE_URL`, restarts, and requires
  `/health/readiness` `db: connected`, a `/key/generate` row in Postgres,
  `NRestarts=0`, no import errors in the journal, and a clean purge. Keep it
  driving the real unit; don't replace it with a hand-run `ExecStart`.
- The workflow also runs on `pull_request` (build + tests only): `release`
  and `apt-repo` are gated on `check.outputs.publish`, which is false for
  PRs. `workflow_dispatch` still publishes.
- Repo: `APT_GPG_PRIVATE_KEY=... build/build-apt-repo.sh site <version> dist/*.deb`
  (needs `dpkg-scanpackages`, `apt-ftparchive`, `gpg`). The key is mandatory: the script
  hard-fails without `APT_GPG_PRIVATE_KEY` (ASCII-armored secret key; optional
  `APT_GPG_PASSPHRASE`) and never builds an unsigned repo.
- Workflow: `.github/workflows/litellm-deb.yml` calls the reusable
  `.github/workflows/publish-apt-repo.yml` after the release; validate YAML with PyYAML `safe_load`.
- Test runs happen in the dev container (`.owncore/devenv.yml` + `Dockerfile.dev` — base image is
  Debian 13 like the target, plus `dpkg-dev`, `apt-utils`, `gnupg2`; no dev server): bring it up,
  then run the commands below through `devenv_exec` rather than host tooling.
- Validate a built repo with apt as non-root: `apt-get update`/`apt-cache policy` with
  `-o Dir::State=... -o Dir::Cache=... -o Dir::Etc=...` pointing at scratch dirs, source in
  `<Dir::Etc>/sources.list.d/*.list` (`deb [signed-by=<keyring>] file:<site> stable main`).

## Conventions

- Maintainer scripts are POSIX sh with `set -e` (dpkg runs them with /bin/sh); build scripts are
  bash with `set -euo pipefail`.
- The venv is built with the `proxy`, `extra_proxy`, `saml` and `healthcheck` extras: the bare litellm CLI exits with
  "Missing dependency ... websockets".
- pip's `--platform` matches the exact PEP 600 tag (no downward expansion):
  `download-wheels.sh` passes one flag per manylinux generation
  (`manylinux2014` + `manylinux_2_24` … `manylinux_2_41`).
- Packages files must use `Filename: pool/main/litellm/...` relative to the repo root
  (`dpkg-scanpackages --arch <a> pool/main/litellm` run from the site dir).
- An arm64 venv cannot be created on an amd64 host (no qemu binfmt here);
  test the venv path with the amd64 wheels, the arm64 side in CI/dev container.

## Do not

- Commit wheels, debs, `build/wheels*`, `build/venv*`, `site/`, or any GPG key material.
- Do not change the `trixie` codename without also bumping the Python version in
  `Depends:` and `download-wheels.sh`.
- Do not add build-time network access or pip/pipx installs to `postinst`;
  everything must run from the venv shipped in the deb.
