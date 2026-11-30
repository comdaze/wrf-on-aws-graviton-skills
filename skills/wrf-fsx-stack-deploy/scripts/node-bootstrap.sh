#!/bin/bash
# Node setup for a WRF stack shared from FSx for Lustre (built by build-wrf-stack.sh under PREFIX).
# Use it as the ParallelCluster CustomActions.OnNodeConfigured script of the head node and the
# compute queues, or run it once with sudo on a standalone node. It installs only the few
# runtime packages the stack uses, keeps MPI shared memory across logouts (RemoveIPC=no), never
# updates the OS, and does not fail the node when the stack has not been built yet (unless
# --require-stack).
#
# Options (ParallelCluster passes CustomActions Args as these arguments):
#   --prefix <dir>          stack prefix (default /fsx)
#   --fsx-dns <name>        mount FSx at /fsx and add it to /etc/fstab when /fsx is not mounted
#   --mountname <name>      FSx MountName, required with --fsx-dns
#   --stack-unlimited       allow jobs to raise the stack limit to unlimited (needed only by
#                           stacks built with HPC_OPT_PROFILE=fast)
#   --require-stack         exit non-zero when the stack does not load (for acceptance runs)
set -euo pipefail

PREFIX=/fsx
FSX_DNS=
FSX_MOUNTNAME=
STACK_UNLIMITED=0
REQUIRE_STACK=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix) PREFIX=$2; shift 2 ;;
        --fsx-dns) FSX_DNS=$2; shift 2 ;;
        --mountname) FSX_MOUNTNAME=$2; shift 2 ;;
        --stack-unlimited) STACK_UNLIMITED=1; shift ;;
        --require-stack) REQUIRE_STACK=1; shift ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
[[ $(id -u) -eq 0 ]] || { echo "run as root (ParallelCluster custom actions do)" >&2; exit 2; }
# The values end up in /etc/fstab and in commands run as root: accept plain names only.
[[ "${PREFIX}" =~ ^/[A-Za-z0-9._/-]+$ && "${PREFIX}" != *..* ]] || { echo "invalid --prefix: ${PREFIX}" >&2; exit 2; }
[[ -z "${FSX_DNS}" || "${FSX_DNS}" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "invalid --fsx-dns: ${FSX_DNS}" >&2; exit 2; }
[[ -z "${FSX_MOUNTNAME}" || "${FSX_MOUNTNAME}" =~ ^[A-Za-z0-9]+$ ]] || { echo "invalid --mountname: ${FSX_MOUNTNAME}" >&2; exit 2; }
log() { echo "[node-bootstrap] $*"; }

# Runtime packages: environment-modules for env.sh, the rest for WRF/WPS run scripts.
pkgs="environment-modules libtirpc tcsh time perl which findutils"
missing=$(for p in ${pkgs}; do rpm -q "${p}" >/dev/null 2>&1 || echo "${p}"; done)
if [[ -n "${missing}" ]]; then
    log "installing: ${missing}"
    dnf install -y ${missing}
fi

# Keep the shared memory of running jobs. With systemd-logind's default RemoveIPC=yes, the end of
# a user's last login session deletes that user's POSIX shared memory, including the /dev/shm
# regions MPI ranks use within a node. On ParallelCluster compute nodes a short "su - <job user>"
# session runs when a job starts and user@<uid> stops about 10 s later (an ssh logout does the
# same). On EFA instances libfabric opens a peer's region on the first message to it, so ranks
# that start inside that window find the regions gone and retry forever (seen with WRF CONUS
# 12 km, 96 ranks on c8g.24xlarge: every rank at 100% CPU, no time step).
logind_conf=/etc/systemd/logind.conf.d/90-hpc-keep-ipc.conf
if [[ "$(cat "${logind_conf}" 2>/dev/null)" != $'[Login]\nRemoveIPC=no' ]]; then
    mkdir -p "$(dirname "${logind_conf}")"
    printf '[Login]\nRemoveIPC=no\n' > "${logind_conf}"
    systemctl restart systemd-logind
    log "systemd-logind: RemoveIPC=no (job shared memory survives session logouts)"
fi

# Mount FSx only when asked and not already mounted (ParallelCluster SharedStorage mounts it
# before this script runs).
if ! findmnt -n -t lustre /fsx >/dev/null 2>&1 && [[ -n "${FSX_DNS}" ]]; then
    [[ -n "${FSX_MOUNTNAME}" ]] || { echo "--fsx-dns needs --mountname" >&2; exit 2; }
    rpm -q lustre-client >/dev/null 2>&1 || dnf install -y lustre-client
    mkdir -p /fsx
    if ! grep -qE '^[^#]\S+[[:space:]]+/fsx[[:space:]]+lustre[[:space:]]' /etc/fstab; then
        echo "${FSX_DNS}@tcp:/${FSX_MOUNTNAME} /fsx lustre _netdev,noatime,flock,nosuid,nodev 0 0" >> /etc/fstab
        log "added /fsx to /etc/fstab"
    fi
    mount /fsx
fi
if ! findmnt -n -t lustre /fsx >/dev/null 2>&1; then
    log "WARN: /fsx is not an FSx for Lustre mount"
    (( REQUIRE_STACK )) && exit 1 || exit 0
fi

# ParallelCluster mounts SharedStorage without nosuid,nodev and cannot be given mount options:
# remount here. Only for this boot; the fstab written by ParallelCluster stays as it is.
# A node must not join with a setuid-capable /fsx (users can write to shared directories there):
# when the remount fails or the options are still missing, the bootstrap fails.
fsx_nosuid_nodev() {
    local o
    o=$(findmnt -n -t lustre -o OPTIONS /fsx 2>/dev/null | head -n1 || true)
    [[ ",${o}," == *,nosuid,* && ",${o}," == *,nodev,* ]]
}
if ! fsx_nosuid_nodev; then
    mount -o remount,nosuid,nodev /fsx 2>/dev/null || true
    fsx_nosuid_nodev || { log "ERROR: /fsx is mounted without nosuid,nodev and the remount did not change that"; exit 1; }
    log "remounted /fsx with nosuid,nodev (this boot only)"
fi

if (( STACK_UNLIMITED )); then
    echo '* - stack unlimited' > /etc/security/limits.d/90-wrf-stack.conf
    log "stack limit may be raised to unlimited (new logins and jobs)"
fi

# Check that the shared stack loads in a clean shell without user dotfiles.
wrf=$(ls -d "${PREFIX}"/aarch64/*/*/WRF-*/main/wrf.exe 2>/dev/null | sort -V | tail -n1 || true)
if [[ -z "${wrf}" ]]; then
    log "WARN: no WRF build under ${PREFIX}/aarch64 yet"
    (( REQUIRE_STACK )) && exit 1 || exit 0
fi
# values are passed as arguments, never parsed as shell code
if env -i HOME=/root PATH=/usr/sbin:/usr/bin:/sbin:/bin bash --noprofile --norc -c \
        'source "$1/scripts/env.sh" 0 0 >/dev/null 2>&1 && command -v mpirun >/dev/null && ! ldd "$2" | grep -q "not found"' \
        _ "${PREFIX}" "${wrf}"; then
    log "stack loads: ${wrf}"
else
    log "WARN: ${PREFIX}/scripts/env.sh 0 0 does not load a working stack for ${wrf}"
    (( REQUIRE_STACK )) && exit 1
fi
exit 0
