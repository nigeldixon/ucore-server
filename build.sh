#!/bin/bash

# Image build script for ghcr.io/nigeldixon/ucore-server (edith).
# Scope: ONLY the three image-level extras — Quadlets themselves live in /etc on the host
# (source-tracked in repo quadlets/, never baked into /usr/share).
# Never touches sshd_config, sshd drop-ins, or firewalld configuration/zones.

set -ouex pipefail

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

### 0. Original ucore-server packages/units (preserved from existing repo build.sh)
# Also bake unzip: edith currently has unzip layered via rpm-ostree (LayeredPackages: unzip),
# which blocks `bootc upgrade`. Baking it lets us drop the local layer during the cutover.

dnf install -y neovim unzip
systemctl enable podman.socket

### 1. OS packages for native Cockpit + bootc page + podcheck

# The uCore base image already ships cockpit-system, cockpit-storaged, cockpit-podman,
# cockpit-files, cockpit-networkmanager, cockpit-selinux, bootc, podman and pcp.
dnf install -y --setopt=install_weak_deps=False \
    skopeo \
    jq \
    cockpit-ws \
    cockpit-ws-selinux

rpm -q rpm-ostree podman cockpit-system cockpit-storaged cockpit-podman cockpit-ws cockpit-ws-selinux skopeo jq

### 2. Cockpit: native cockpit-ws service + cockpit.socket (no ws container)

# Remove uCore's ws container definition (cockpit-ws.container on newer uCore) so the
# Quadlet generator never creates a cockpit-ws container unit. Older images (including
# edith's currently booted one) have no such file and started Cockpit from a static
# podman-run cockpit.service instead; installing cockpit-ws replaces that unit below.
rm -f /usr/share/containers/systemd/cockpit-ws.container
test ! -e /usr/share/containers/systemd/cockpit-ws.container

# Installing cockpit-ws puts the native /usr/lib/systemd/system/cockpit.service in place
# (replacing uCore's unowned wrapper/static unit); it runs /usr/libexec/cockpit-tls.
rpm -qf /usr/lib/systemd/system/cockpit.service | grep -q '^cockpit-ws-'
grep -q 'ExecStart=/usr/libexec/cockpit-tls' /usr/lib/systemd/system/cockpit.service
grep -q 'ListenStream=9090' /usr/lib/systemd/system/cockpit.socket

# Native cockpit.service has no [Install] — remove any default.target.wants/cockpit.service symlinks.
systemctl disable cockpit.service || true
rm -f /etc/systemd/system/default.target.wants/cockpit.service
rm -f /usr/lib/systemd/system/default.target.wants/cockpit.service
rm -f /usr/lib/systemd/system/multi-user.target.wants/cockpit.service
test ! -e /etc/systemd/system/cockpit.service
test ! -e /etc/systemd/system/default.target.wants/cockpit.service
test ! -e /usr/lib/systemd/system/default.target.wants/cockpit.service

# Socket activation on :9090. TLS cert auto-generated on first start by cockpit-certificate-ensure.
systemctl enable cockpit.socket
test -L /etc/systemd/system/sockets.target.wants/cockpit.socket

### 3. cockpit-bootc (pinned release noarch RPM)

COCKPIT_BOOTC_VER=1.2.0
COCKPIT_BOOTC_SHA256=4bc530d6d5f079c6e2bd7f6385867658a6d8dcca0fbf3d7a1200ac1c405ddf70
COCKPIT_BOOTC_URL="https://github.com/pbuchan-rh/cockpit-bootc/releases/download/${COCKPIT_BOOTC_VER}/cockpit-bootc-${COCKPIT_BOOTC_VER}-1.el10.noarch.rpm"

curl -fSL --retry 3 "$COCKPIT_BOOTC_URL" -o "$WORK_DIR/cockpit-bootc.rpm"
echo "${COCKPIT_BOOTC_SHA256}  ${WORK_DIR}/cockpit-bootc.rpm" | sha256sum -c -
dnf install -y --setopt=install_weak_deps=False "$WORK_DIR/cockpit-bootc.rpm"
test -f /usr/share/cockpit/bootc/manifest.json

### 4. Update alerts (podcheck) + selective auto-update timer

# regctl binary required by podcheck (avoids podcheck trying to download it into read-only /usr/libexec).
REGCTL_VER=v0.12.1
case "$(uname -m)" in
    x86_64)
        REGCTL_ARCH=amd64
        REGCTL_SHA256=8dce4cda2c628b0eda89665f7dbaf7fbbeeef0a9cd4b248a31d310ecad447fe6
        ;;
    aarch64)
        REGCTL_ARCH=arm64
        REGCTL_SHA256=b26f2e3dfee27037291766f2b43ad5f7d83f2799bc8829e35b3899ea91f4b3ad
        ;;
    *)
        echo "Unsupported architecture: $(uname -m)" >&2
        exit 1
        ;;
esac

curl -fSL --retry 3 "https://github.com/regclient/regclient/releases/download/${REGCTL_VER}/regctl-linux-${REGCTL_ARCH}" \
    -o "$WORK_DIR/regctl"
echo "${REGCTL_SHA256}  ${WORK_DIR}/regctl" | sha256sum -c -
install -o root -g root -m 0755 "$WORK_DIR/regctl" /usr/bin/regctl
regctl version

# podcheck v1.3.3 tarball WITHOUT upstream podcheck.config (per-user config lives in ~/.config/podcheck.config).
PODCHECK_VER=v1.3.3
PODCHECK_SHA256=cb51df5bd3434b43fa4f5ed9b8d94f57ec5d04b3b767a5a2e898cf84d4be5b4a
PODCHECK_URL="https://github.com/sudo-kraken/podcheck/releases/download/${PODCHECK_VER}/podcheck-${PODCHECK_VER}.tar.gz"

curl -fSL --retry 3 "$PODCHECK_URL" -o "$WORK_DIR/podcheck.tar.gz"
echo "${PODCHECK_SHA256}  ${WORK_DIR}/podcheck.tar.gz" | sha256sum -c -

mkdir -p /usr/libexec/podcheck
tar -xzf "$WORK_DIR/podcheck.tar.gz" -C /usr/libexec/podcheck \
    --exclude='./podcheck.config' --exclude='podcheck.config'
rm -f /usr/libexec/podcheck/podcheck.config
chown -R root:root /usr/libexec/podcheck
chmod 0755 /usr/libexec/podcheck/podcheck.sh
chmod 0755 /usr/libexec/podcheck/notify_templates/*.sh
chmod -R go-w /usr/libexec/podcheck
cp /usr/libexec/podcheck/notify_templates/urls.list /usr/libexec/podcheck/urls.list
ln -sfn /usr/libexec/podcheck/podcheck.sh /usr/bin/podcheck

test ! -e /usr/libexec/podcheck/podcheck.config
test -f /usr/libexec/podcheck/notify_templates/notify_v2.sh
podcheck -v

# Per-user podcheck units (NOT enabled globally; enabled per user once ntfy config exists).
cat > /usr/lib/systemd/user/podcheck.service <<'EOF'
[Unit]
Description=podcheck container image update check (notify only)

[Service]
Type=oneshot
ExecStart=/usr/bin/podcheck -n -i -m
TimeoutStartSec=300
EOF

cat > /usr/lib/systemd/user/podcheck.timer <<'EOF'
[Unit]
Description=Daily podcheck container update check

[Timer]
OnCalendar=daily
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
EOF

# Global user timer for selective auto-update: touches ONLY containers with
# io.containers.autoupdate="registry" (Quadlet AutoUpdate=registry), never digest-pinned ones.
systemctl --global enable podman-auto-update.timer
test -L /etc/systemd/user/timers.target.wants/podman-auto-update.timer

### 5. Metrics + OS update policy (stage in background, apply on user reboot)

systemctl enable pmcd.service pmlogger.service pmproxy.service

systemctl disable bootc-fetch-apply-updates.timer || true
rm -f /etc/systemd/system/timers.target.wants/bootc-fetch-apply-updates.timer
rm -f /usr/lib/systemd/system/timers.target.wants/bootc-fetch-apply-updates.timer
test ! -e /etc/systemd/system/timers.target.wants/bootc-fetch-apply-updates.timer
test ! -e /usr/lib/systemd/system/timers.target.wants/bootc-fetch-apply-updates.timer

# uCore preset (10-ucore.preset) disables zincati.service (Cincinnati cannot update custom :latest tags)
# and enables rpm-ostreed-automatic.timer with AutomaticUpdatePolicy=stage (stage only, apply on user reboot).
systemctl disable zincati.service || true
rm -f /etc/systemd/system/multi-user.target.wants/zincati.service
rm -f /usr/lib/systemd/system/multi-user.target.wants/zincati.service
test ! -e /etc/systemd/system/multi-user.target.wants/zincati.service
test ! -e /usr/lib/systemd/system/multi-user.target.wants/zincati.service

systemctl unmask rpm-ostreed-automatic.service || true
test ! -L /etc/systemd/system/rpm-ostreed-automatic.service || \
    test "$(readlink /etc/systemd/system/rpm-ostreed-automatic.service)" != "/dev/null"
systemctl enable rpm-ostreed-automatic.timer || true
grep -q 'AutomaticUpdatePolicy=stage' /etc/rpm-ostreed.conf
if [ ! -e /etc/systemd/system/timers.target.wants/rpm-ostreed-automatic.timer ]; then
    ln -s /usr/lib/systemd/system/rpm-ostreed-automatic.timer \
        /etc/systemd/system/timers.target.wants/rpm-ostreed-automatic.timer
fi
test -L /etc/systemd/system/timers.target.wants/rpm-ostreed-automatic.timer
test -f /usr/lib/systemd/system/rpm-ostreed-automatic.service
