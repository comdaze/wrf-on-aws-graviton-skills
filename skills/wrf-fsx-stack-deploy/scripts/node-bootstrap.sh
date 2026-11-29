#!/bin/bash
set -euo pipefail

# ParallelCluster CustomActions.OnNodeConfigured script for AL2023 arm64 nodes.
# It installs only small runtime/support packages. It does not update the OS.
dnf install -y \
    libtirpc \
    tcsh \
    time \
    perl \
    which \
    findutils

WRF_VERSION=${WRF_VERSION:-4.6.0}
PREFIX=${PREFIX:-/fsx/wrf-stack/${WRF_VERSION}}

# Persist the FSx for Lustre mount so it comes back after a reboot, then mount it.
# FSX_DNS (file system DNS name) and FSX_MOUNTNAME are required
# unless /fsx is already mounted and listed in /etc/fstab.
FSTAB_LINE="${FSX_DNS:-}@tcp:/${FSX_MOUNTNAME:-} /fsx lustre _netdev,noatime,flock 0 0"
if ! grep -qE '^[^#].*[[:space:]]/fsx[[:space:]]+lustre[[:space:]]' /etc/fstab; then
    : "${FSX_DNS:?set FSX_DNS to the FSx for Lustre DNS name}"
    : "${FSX_MOUNTNAME:?set FSX_MOUNTNAME to the FSx for Lustre mount name}"
    rpm -q lustre-client >/dev/null 2>&1 || dnf install -y lustre-client
    mkdir -p /fsx
    echo "${FSTAB_LINE}" >> /etc/fstab
fi
findmnt -t lustre /fsx >/dev/null 2>&1 || mount /fsx

findmnt -t lustre /fsx >/dev/null 2>&1 || {
    echo "ERROR: FSx for Lustre must be mounted at /fsx before this script runs" >&2
    exit 1
}

test -r "${PREFIX}/env.sh" || {
    echo "ERROR: ${PREFIX}/env.sh is missing" >&2
    exit 1
}

# Verify that the shared stack can initialize without user dotfiles.
env -i HOME=/root PATH=/usr/sbin:/usr/bin:/sbin:/bin PREFIX="${PREFIX}" WRF_VERSION="${WRF_VERSION}" \
    bash --noprofile --norc -c \
    'source "${PREFIX}/env.sh" && test -x "$WRF_DIR/main/wrf.exe"'
