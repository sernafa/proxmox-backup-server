# syntax=docker/dockerfile:1

# ------------------------------------------------------------------------------
# Proxmox Backup Server in a container.
#
# Built on the official Debian "trixie" packages published by Proxmox in the
# public `pbs-no-subscription` repository. PBS expects a full Debian host
# (systemd, kernel, initramfs tooling), so the package maintainer scripts are
# defused at build time and the daemons are supervised by a small entrypoint
# script at runtime instead of systemd.
# ------------------------------------------------------------------------------
FROM debian:trixie-slim

ARG VERSION="0.0.0"

ENV DEBCONF_NOWARNINGS="yes" \
    DEBIAN_FRONTEND="noninteractive" \
    DEBCONF_NONINTERACTIVE_SEEN="true" \
    LANG="C.UTF-8"

SHELL ["/bin/bash", "-o", "errexit", "-o", "pipefail", "-c"]

# --- Base tooling -------------------------------------------------------------
# Keep this intentionally small: everything here is needed at runtime.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        dnsutils \
        gnupg \
        gosu \
        iproute2 \
        iputils-ping \
        nano \
        netcat-openbsd \
        nfs-common \
        procps \
        rsyslog \
        tini \
        traceroute \
    && rm -rf /var/lib/apt/lists/*

# --- Container shims -----------------------------------------------------------
# Defuse the assumptions PBS packages make about the host system:
#   * services must not be started by maintainer scripts (no init running)
#   * systemctl calls are no-ops while packages are configured
#   * update-initramfs has no kernel to build an image for
#   * unshare(1) must not attempt to create namespaces inside the build
# Kernel and firmware packages are pinned away entirely: they are dead weight
# in a container.
RUN set -eux; \
    printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; \
    chmod +x /usr/sbin/policy-rc.d; \
    printf '#!/bin/sh\nexit 0\n' > /usr/local/sbin/systemctl; \
    chmod +x /usr/local/sbin/systemctl; \
    dpkg-divert --local --add --divert /usr/sbin/update-initramfs.distrib \
        /usr/sbin/update-initramfs; \
    printf '#!/bin/sh\nexit 0\n' > /usr/sbin/update-initramfs; \
    chmod +x /usr/sbin/update-initramfs; \
    dpkg-divert --local --add --divert /usr/bin/unshare.distrib \
        /usr/bin/unshare; \
    printf '#!/bin/sh\nwhile [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done\n[ "$#" -gt 0 ] && shift\nexec "$@"\n' \
        > /usr/bin/unshare; \
    chmod +x /usr/bin/unshare; \
    printf '%s\n' \
        'Package: proxmox-default-kernel proxmox-kernel-* pve-firmware' \
        'Pin: release *' \
        'Pin-Priority: -1' \
        > /etc/apt/preferences.d/90-no-kernel

# --- Proxmox Backup Server ------------------------------------------------------
RUN set -eux; \
    curl -fsSL \
        https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg \
        -o /usr/share/keyrings/proxmox-archive-keyring-trixie.gpg; \
    printf '%s\n' \
        'Types: deb' \
        'URIs: http://download.proxmox.com/debian/pbs' \
        'Suites: trixie' \
        'Components: pbs-no-subscription' \
        'Signed-By: /usr/share/keyrings/proxmox-archive-keyring-trixie.gpg' \
        > /etc/apt/sources.list.d/pbs-no-subscription.sources; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        proxmox-backup-server \
        proxmox-backup-client; \
    rm -f /etc/apt/sources.list.d/pbs-enterprise.*; \
    apt-mark hold proxmox-backup-server proxmox-backup-client; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

# The systemctl shim is only needed while packages are being configured.
RUN rm -f /usr/local/sbin/systemctl

# --- Runtime wiring --------------------------------------------------------------
COPY docker/rsyslog.conf /etc/rsyslog.conf
COPY docker/entrypoint.sh docker/maintenance.sh docker/pbs-password /usr/local/bin/

RUN chmod 755 /usr/local/bin/entrypoint.sh /usr/local/bin/maintenance.sh /usr/local/bin/pbs-password \
    && echo "$VERSION" > /etc/pbs-version

ENV PASSWORD="root" \
    TZ="UTC"

EXPOSE 8007

VOLUME ["/etc/proxmox-backup", "/var/lib/proxmox-backup"]

HEALTHCHECK --interval=60s --timeout=15s --start-period=90s --retries=3 \
    CMD ["curl", "-kfsS", "https://localhost:8007/", "-o", "/dev/null"]

LABEL org.opencontainers.image.title="Proxmox Backup Server (Docker)" \
      org.opencontainers.image.description="Proxmox Backup Server from the official Debian repository, containerized without systemd." \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.licenses="MIT"

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint.sh"]
