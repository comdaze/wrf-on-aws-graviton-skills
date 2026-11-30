#!/usr/bin/env bash
# Build the WRF stack (Arm compiler, Open MPI, HDF5/NetCDF/PnetCDF, WRF, WPS, WRFDA, OBSGRID)
# onto FSx for Lustre with the bundled builder (../builder/hpc_build.sh),
# in the background, then run its acceptance check.
#
#   build-wrf-stack.sh start    check prerequisites and start the build in the background
#   build-wrf-stack.sh run      same, in the foreground (for sbatch on a compute node)
#   build-wrf-stack.sh status   stage, whether it is running, last log lines
#   build-wrf-stack.sh verify   run ${PREFIX}/scripts/wrf_verify.sh on this node (only when PREFIX and
#                               the script are root's); a plain "verify" that passes after a failed
#                               acceptance check sets the stage from verify-failed to done
#
# Run as a regular user with sudo rights (for example ec2-user), on a Graviton node that has
# FSx for Lustre mounted at /fsx: a standalone build instance, or a compute node of the queue
# the stack is built for (sbatch, see SKILL.md). Rerunning start resumes: the builder skips
# modules that are already recorded in ${PREFIX}/aarch64/.world.
# PREFIX must belong to root and not be group/world writable (no sticky bit exception; not a
# 1777 /fsx: use e.g. PREFIX=/fsx/wrf-stack/4.6.0), the directories above it likewise unless
# sticky; a missing PREFIX is created that way. Existing ${PREFIX}/{scripts,src-cache} must be
# root's throughout, ${PREFIX}/{aarch64,log,spooler} root's or this user's. Keep the skill copy
# outside PREFIX (e.g. /fsx/src/wrf-skills), in directories of root or this user only.
#
# Environment:
#   HPC_BUILDER_DIR   builder directory, default ../builder next to this script
#   HPC_BUILDER_SHA256  required: the builder-sha256 printed by package-skills.sh where the skills
#                     were packed (or builder/README.md on a trusted clone); a copy that differs is refused
#   PREFIX            install prefix, must be on FSx for Lustre (default /fsx)
#   HPC_SRC_S3        s3:// source cache (China regions); needs AWS_REGION and S3 read access
#   HPC_SRC_CACHE     local or FSx directory with the source archives instead of HPC_SRC_S3
#   HPC_CPU_TARGET    -mcpu target, default neoverse-v2 (Graviton4: c8g)
#   HPC_OPT_PROFILE   ieee (default: -O3 -mcpu, IEEE floating point) or fast (-Ofast + ArmPL,
#                     jobs then need ulimit -s unlimited)
#   WRF_VERSION, WPS_VERSION, WRFDA_VERSION   default 4.6.0
#   OBSGRID_VERSION   OBSGRID commit, default the one pinned in the builder
#   MODULES           default "wrf wps wrfda obsgrid"
#   HPC_BUILD_WORKDIR node-local directory for the build tree (default /var/tmp/wrf-stack-build-<user>,
#                     mode 0700; an existing one must belong to the user and not be a symlink).
#                     The builder is copied there, so compiling does not hit FSx for every small
#                     file; only PREFIX is on FSx. Set it empty to build inside HPC_BUILDER_DIR.
set -Eeuo pipefail

CMD=${1:-}
PREFIX=${PREFIX:-/fsx}
LOG_DIR=${PREFIX}/log
RUN_LOG=${LOG_DIR}/wrf-stack-build.log
STAGE_FILE=${LOG_DIR}/wrf-stack-build.stage
PID_FILE=${LOG_DIR}/wrf-stack-build.pid
export HPC_CPU_TARGET=${HPC_CPU_TARGET:-neoverse-v2}
export HPC_OPT_PROFILE=${HPC_OPT_PROFILE:-ieee}
WRF_VERSION=${WRF_VERSION:-4.6.0}
WPS_VERSION=${WPS_VERSION:-4.6.0}
WRFDA_VERSION=${WRFDA_VERSION:-4.6.0}
OBSGRID_VERSION=${OBSGRID_VERSION:-}
MODULES=${MODULES:-wrf wps wrfda obsgrid}
HPC_BUILD_WORKDIR=${HPC_BUILD_WORKDIR-/var/tmp/wrf-stack-build-$(id -un)}
HPC_BUILDER_DIR=${HPC_BUILDER_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../builder" 2>/dev/null && pwd)}

die() { echo "ERROR: $*" >&2; exit 1; }
ts() { TZ=${TZ:-Asia/Shanghai} date '+%F %T %Z'; }

# The PID file holds "<host> <pid> [<Slurm job id>]": a build started with sbatch runs on a
# compute node, so a PID alone means nothing on the head node.
record_pid() { echo "$(hostname -s) $1 ${SLURM_JOB_ID:-}" > "${PID_FILE}"; }

# Prints how the recorded build runs, nothing when it does not:
#   "pid <pid>"                           on this host, the process is alive
#   "job <id> on <host> (<Slurm state>)"  on another host, Slurm reports the job
#   "on <host> (cannot confirm from here)"  on another host without a job squeue can check
running_pid() {
    local host pid job state
    { read -r host pid job < "${PID_FILE}"; } 2>/dev/null || return 0
    if [[ -z "${pid}" && "${host}" =~ ^[0-9]+$ ]]; then pid=${host}; host=$(hostname -s); fi   # old format: a PID
    [[ "${pid}" =~ ^[0-9]+$ ]] || return 0
    if [[ "${host}" == "$(hostname -s)" ]]; then
        kill -0 "${pid}" 2>/dev/null && echo "pid ${pid}"
        return 0
    fi
    if [[ "${job}" =~ ^[0-9]+$ ]] && command -v squeue >/dev/null 2>&1; then
        state=$(squeue -h -j "${job}" -o %T 2>/dev/null | head -n1 || true)
        [[ -n "${state}" ]] && echo "job ${job} on ${host} (${state})"
        return 0
    fi
    echo "on ${host} (cannot confirm from here)"
}

# refuse a second build while one may be running, also on another node (sbatch)
not_running() {
    local r
    r=$(running_pid)
    [[ -z "${r}" ]] || die "a build is already running (${r}); see: $0 status. If it is not running any more (the node is gone), remove ${PID_FILE}"
}

# 0 when every directory from $1 up to / belongs to an allowed owner ($2: "root" or
# "root-or-me") and is not group/world writable unless it has the sticky bit
dir_chain_ok() {
    local d=$1 who=$2 uid mode
    while :; do
        read -r uid mode < <(stat -c '%u %A' -- "${d}" 2>/dev/null) || { echo "${d}"; return 1; }
        if [[ "${uid}" != 0 && ( "${who}" != root-or-me || "${uid}" != "$(id -u)" ) ]] ||
           ! [[ ( "${mode:0:1}" == d && "${mode:9:1}" == t ) || ( "${mode:5:1}" != w && "${mode:8:1}" != w ) ]]; then
            echo "${d}"; return 1
        fi
        [[ "${d}" == / ]] && return 0
        d=$(dirname -- "${d}")
    done
}

# The builder copy runs with this user's sudo rights: nobody else may be able to change it.
check_builder_dir() {
    local real bad
    real=$(cd "${HPC_BUILDER_DIR}" && pwd -P) || die "cannot enter ${HPC_BUILDER_DIR}"
    bad=$(dir_chain_ok "${real}" root-or-me) ||
        die "${bad} (at or above HPC_BUILDER_DIR=${HPC_BUILDER_DIR}) belongs to another user or is writable by other users without the sticky bit; keep the skill copy in a directory of your own, e.g. /fsx/src/wrf-skills"
    bad=$(find "${real}/" -type l -print -quit 2>/dev/null)
    [[ -z "${bad}" ]] ||
        die "${bad} in HPC_BUILDER_DIR is a symlink; the skill copy must not contain symlinks (unpack a fresh copy; package-skills.sh follows links when it packs)"
    bad=$(find "${real}/" \( -perm -g+w -o -perm -o+w -o \( ! -user 0 ! -user "$(id -u)" \) \) -print -quit 2>/dev/null)
    [[ -z "${bad}" ]] ||
        die "${bad} in HPC_BUILDER_DIR is group/world writable or belongs to another user; fix it (chmod -R go-w ${real}) or unpack a fresh copy of the skill"
}

# 0 when PREFIX $1 (a real path) is safe: it belongs to root and is not group/world writable
# (no sticky-bit exception: anybody could then put their own entries into it), and every directory
# above it belongs to root and is not group/world writable unless it has the sticky bit. Prints the
# first directory that fails.
prefix_chain_ok() {
    local uid mode
    read -r uid mode < <(stat -c '%u %A' -- "$1" 2>/dev/null) || { echo "$1"; return 1; }
    if [[ "${uid}" != 0 || "${mode:5:1}" == w || "${mode:8:1}" == w ]]; then echo "$1"; return 1; fi
    [[ "$1" == / ]] && return 0
    dir_chain_ok "$(dirname -- "$1")" root
}

# Every library of the stack must resolve through root-owned directories that other users cannot
# change (wrf_verify.sh checks this after the build), and ${PREFIX}/scripts is run with sudo rights
# by "verify": PREFIX belongs to root and is not group/world writable (a 1777 /fsx is not
# acceptable as PREFIX itself), and so does every directory above it unless it is sticky.
check_prefix_owner() {
    local bad
    if [[ ! -e "${PREFIX}" ]]; then
        sudo install -d -o root -g root -m 0755 "${PREFIX}"
    fi
    [[ -d "${PREFIX}" && ! -L "${PREFIX}" ]] || die "PREFIX=${PREFIX} must be a directory, not a symlink"
    bad=$(prefix_chain_ok "$(cd "${PREFIX}" && pwd -P)") ||
        die "${bad} (PREFIX=${PREFIX} or above) must belong to root and not be group/world writable (a sticky bit is accepted only above PREFIX, not on PREFIX itself); otherwise the acceptance check fails after the build. Fix: sudo chown root:root ${bad} && sudo chmod go-w,a-t ${bad}. On a 1777 /fsx do not use PREFIX=/fsx; use a dedicated directory such as PREFIX=/fsx/wrf-stack/4.6.0. Keep the skill copy outside PREFIX, e.g. /fsx/src/wrf-skills"
}

# Paths the build writes below PREFIX (hpc_build.sh and modules/*.sh): scripts, ${SARCH} (aarch64),
# src-cache, log, spooler. Existing ones are checked before compiling, because the build runs with
# sudo in them and ${PREFIX}/scripts is executed by verify. Other directories under PREFIX
# (src, wrf-runs, data) are not part of the build and are not checked.
check_prefix_content() {
    local p bad uid mode
    for p in log spooler; do
        [[ -e "${PREFIX}/${p}" || -L "${PREFIX}/${p}" ]] || continue
        [[ ! -L "${PREFIX}/${p}" ]] || die "${PREFIX}/${p} is a symlink; remove it"
        read -r uid mode < <(stat -c '%u %A' -- "${PREFIX}/${p}")
        if [[ "${uid}" != 0 && "${uid}" != "$(id -u)" ]] || [[ "${mode:5:1}" == w || "${mode:8:1}" == w ]]; then
            die "${PREFIX}/${p} must belong to root or $(id -un) and not be group/world writable. Fix: sudo chown $(id -un) ${PREFIX}/${p} && sudo chmod go-w ${PREFIX}/${p}"
        fi
    done
    # scripts and src-cache are written by root only. In aarch64 the builder installs the libraries
    # as root but compiles WRF, WPS, WRFDA and OBSGRID as the build user, so a resumed build finds
    # this user's files there: root or this user, nobody else. Symlinks are not followed; a link
    # itself must belong to an allowed owner.
    for p in scripts src-cache aarch64; do
        [[ -e "${PREFIX}/${p}" || -L "${PREFIX}/${p}" ]] || continue
        [[ ! -L "${PREFIX}/${p}" ]] || die "${PREFIX}/${p} is a symlink; remove it"
        if [[ "${p}" == aarch64 ]]; then
            bad=$(find "${PREFIX}/${p}" -xdev \( \( ! -user 0 ! -user "$(id -u)" \) -o \( ! -type l \( -perm -g+w -o -perm -o+w \) \) \) -print -quit 2>/dev/null)
            [[ -z "${bad}" ]] ||
                die "${bad} (under ${PREFIX}/${p}) belongs to another user or is group/world writable; the build runs with sudo rights there. Fix: sudo chmod -R go-w ${PREFIX}/${p} for writable entries; remove ${PREFIX}/${p} if it is not a build of root or $(id -un)"
        else
            bad=$(find "${PREFIX}/${p}" -xdev \( ! -user 0 -o \( ! -type l \( -perm -g+w -o -perm -o+w \) \) \) -print -quit 2>/dev/null)
            [[ -z "${bad}" ]] ||
                die "${bad} (under ${PREFIX}/${p}) does not belong to root or is group/world writable; the build and verify run it with sudo rights. Fix: sudo chown -R root:root ${PREFIX}/${p} && sudo chmod -R go-w ${PREFIX}/${p}, or remove ${PREFIX}/${p} if it is not a build of yours"
        fi
    done
}

# Create or reuse a directory that only this user can change: owned by the user, mode 0700, not
# a symlink, in a parent that other users cannot rename entries in. The builder copy runs from
# there with sudo rights, so nobody else may be able to swap files in it.
private_dir() {
    local d=$1 parent owner mode
    parent=$(dirname "${d}")
    [[ -d "${parent}" && ! -L "${parent}" ]] || { echo "ERROR: ${parent} must be an existing directory" >&2; return 1; }
    read -r owner mode < <(stat -c '%u %a' "${parent}")
    if [[ "${owner}" != 0 && "${owner}" != "$(id -u)" ]] || (( (8#${mode} & 8#022) && !(8#${mode} & 8#1000) )); then
        echo "ERROR: ${parent} is writable by other users without the sticky bit; choose another HPC_BUILD_WORKDIR" >&2
        return 1
    fi
    mkdir -m 0700 "${d}" 2>/dev/null || true
    if [[ -L "${d}" || ! -d "${d}" || "$(stat -c %u "${d}")" != "$(id -u)" ]]; then
        echo "ERROR: ${d} is not a directory owned by $(id -un) (or is a symlink); remove it or set HPC_BUILD_WORKDIR" >&2
        return 1
    fi
    chmod 0700 "${d}"
}

# newest hpc_build log: the copy mirrored to FSx when building in a local work dir, else the builder's
builder_log() { ls -t "${LOG_DIR}"/hpc_build-*.log "${HPC_BUILDER_DIR:-/nonexistent}"/hpc_build/.hpc_build-*.log 2>/dev/null | head -n1; }

preflight() {
    [[ $(id -u) -ne 0 ]] || die "run as a regular user with sudo rights (for example ec2-user), not as root"
    sudo -n true 2>/dev/null || die "$(id -un) needs passwordless sudo"
    [[ "$(uname -m)" == aarch64 ]] || die "this stack is built on Graviton (aarch64); this host is $(uname -m)"
    # PREFIX may not exist yet: check the file system of its nearest existing parent
    local base=${PREFIX}
    while [[ ! -e "${base}" && "${base}" != / ]]; do base=$(dirname "${base}"); done
    findmnt -n -t lustre -T "${base}" >/dev/null 2>&1 || die "${PREFIX} is not on FSx for Lustre; mount FSx at /fsx first"
    [[ -n "${HPC_BUILDER_DIR:-}" && -x "${HPC_BUILDER_DIR}/hpc_build.sh" ]] ||
        die "builder not found (expected ../builder/hpc_build.sh next to this script, or set HPC_BUILDER_DIR)"
    check_builder_dir
    check_prefix_owner
    check_prefix_content
    local f
    for f in modules/obsgrid.sh modules/sources.lock scripts/wrf_verify.sh scripts/wrf_common.sh; do
        [[ -e "${HPC_BUILDER_DIR}/${f}" ]] || die "${HPC_BUILDER_DIR} lacks ${f}; it is not the builder this skill needs"
    done
    # record what is built: the project commit in a git checkout; always the sha256 of the builder
    # tree (file names and contents), so a copy outside git can be compared with a release
    local tree_sha version
    tree_sha=$(cd "${HPC_BUILDER_DIR}" && find . \( -path ./hpc_build -o -name .git \) -prune -o \( -type f -o -type l \) -print0 | LC_ALL=C sort -z |
        xargs -0 sha256sum | sha256sum | awk '{print $1}') || tree_sha=
    [[ "${tree_sha}" =~ ^[0-9a-f]{64}$ ]] || die "cannot compute the sha256 of ${HPC_BUILDER_DIR}"
    # The builder runs with sudo rights: it must be the tree the operator vouched for, i.e. match the
    # builder-sha256 package-skills.sh printed where the skills were packed. Always required: the
    # tree itself (a .git in it, for instance) cannot vouch for itself.
    [[ -n "${HPC_BUILDER_SHA256:-}" ]] ||
        die "set HPC_BUILDER_SHA256 to the builder-sha256 that package-skills.sh printed on the machine where the skills were packed (for a git clone, the value of the command in builder/README.md on a trusted clone); the builder runs with sudo rights"
    [[ "${HPC_BUILDER_SHA256}" =~ ^[0-9a-f]{64}$ ]] || die "HPC_BUILDER_SHA256 must be 64 lowercase hex digits"
    [[ "${tree_sha}" == "${HPC_BUILDER_SHA256}" ]] ||
        die "the builder-sha256 of ${HPC_BUILDER_DIR} differs from HPC_BUILDER_SHA256=${HPC_BUILDER_SHA256}: this copy is not the one that was packed; unpack the archive again after checking its sha256 (do not take the value from this copy)"
    if git -C "${HPC_BUILDER_DIR}" rev-parse HEAD >/dev/null 2>&1; then
        [[ -z "$(git -C "${HPC_BUILDER_DIR}" status --porcelain -- .)" ]] ||
            die "${HPC_BUILDER_DIR} has uncommitted changes; commit them first so the build can be traced"
        BUILDER_COMMIT="project=$(git -C "${HPC_BUILDER_DIR}" rev-parse --short=12 HEAD) builder-sha256=${tree_sha}"
    else
        version=$(awk -F'"' '/^  version:/ {print $2; exit}' "${HPC_BUILDER_DIR}/../SKILL.md" 2>/dev/null)
        [[ -n "${version}" ]] || die "not a git checkout and no version in ${HPC_BUILDER_DIR}/../SKILL.md; install the skill from a release or a git clone"
        BUILDER_COMMIT="skill-version=${version} builder-sha256=${tree_sha}"
        echo "builder ${HPC_BUILDER_DIR}: not a git checkout; skill ${version}, builder-sha256 ${tree_sha} matches HPC_BUILDER_SHA256" >&2
    fi
    if [[ -n "${HPC_SRC_S3:-}" ]]; then
        [[ -n "${AWS_REGION:-}" ]] || die "HPC_SRC_S3 needs AWS_REGION"
        command -v aws >/dev/null || die "HPC_SRC_S3 needs the aws CLI"
        # probe one archive with GetObject only: ParallelCluster S3Access grants no s3:ListBucket
        local probe
        probe=$(awk '$1 !~ /^#/ && NF >= 2 && $2 ~ /^openmpi-/ {print $2; exit}' "${HPC_BUILDER_DIR}/modules/sources.lock")
        local s3path=${HPC_SRC_S3#s3://} bucket key
        s3path=${s3path%/}
        bucket=${s3path%%/*}
        key=${s3path#"${bucket}"}; key=${key#/}; key=${key:+${key}/}${probe}
        # HeadObject is authorised by s3:GetObject
        aws s3api head-object --region "${AWS_REGION}" --bucket "${bucket}" --key "${key}" >/dev/null 2>&1 ||
            die "cannot read s3://${bucket}/${key}; the instance role needs s3:GetObject on ${HPC_SRC_S3}"
    fi
    case "${HPC_OPT_PROFILE}" in ieee|fast) ;; *) die "HPC_OPT_PROFILE must be ieee or fast" ;; esac
    if [[ -n "${HPC_BUILD_WORKDIR}" ]]; then private_dir "${HPC_BUILD_WORKDIR}" || exit 1; fi
    local free_gb
    free_gb=$(df -BG --output=avail "${base}" | tail -n1 | tr -dc 0-9)
    (( free_gb >= 40 )) || die "${PREFIX} has ${free_gb} GiB free; the build needs about 40 GiB"
}

run_build() {   # runs in the background
    exec >> "${RUN_LOG}" 2>&1
    local m version rc
    echo "[$(ts)] start prefix=${PREFIX} builder=${HPC_BUILDER_DIR} commit=${BUILDER_COMMIT} cpu=${HPC_CPU_TARGET} profile=${HPC_OPT_PROFILE} modules=${MODULES} workdir=${HPC_BUILD_WORKDIR:-builder-dir}"
    local mirror_pid=
    if [[ -n "${HPC_BUILD_WORKDIR}" ]]; then
        private_dir "${HPC_BUILD_WORKDIR}" || { echo failed-workdir > "${STAGE_FILE}"; return 1; }
        local work="${HPC_BUILD_WORKDIR}/builder"
        rm -rf "${work}" && mkdir -m 0700 "${work}"
        tar -C "${HPC_BUILDER_DIR}" --exclude=./hpc_build --exclude=./.git -cf - . | tar -C "${work}" -xf -
        # the copy must match the checked builder file by file
        diff -rq --exclude=hpc_build --exclude=.git "${HPC_BUILDER_DIR}" "${work}" > /dev/null ||
            { echo "[$(ts)] ERROR: the builder copy in ${work} differs from ${HPC_BUILDER_DIR}"; echo failed-workdir > "${STAGE_FILE}"; return 1; }
        cd "${work}"
        # mirror the hpc_build log to FSx so status works from the head node
        ( while sleep 30; do for f in "${work}"/hpc_build/.hpc_build-*.log; do
              [[ -f "${f}" ]] && cp -f "${f}" "${LOG_DIR}/hpc_build-$(hostname -s).log"; done; done ) &
        mirror_pid=$!
        # "|| true": wait returns 143 for the killed loop, which under set -e ("run") would end the
        # script with 143 after a successful build and fail the sbatch job
        trap '[[ -n "${mirror_pid}" ]] && { kill "${mirror_pid}"; wait "${mirror_pid}"; } 2>/dev/null || true; cp -f "${work}"/hpc_build/.hpc_build-*.log "${LOG_DIR}/hpc_build-$(hostname -s).log" 2>/dev/null || true' RETURN
    else
        cd "${HPC_BUILDER_DIR}"
    fi
    for m in ${MODULES}; do
        case "${m}" in
            wrf) version=${WRF_VERSION} ;;
            wps) version=${WPS_VERSION} ;;
            wrfda) version=${WRFDA_VERSION} ;;
            obsgrid) version=${OBSGRID_VERSION} ;;
            *) version= ;;
        esac
        echo "building-${m}" > "${STAGE_FILE}"
        echo "[$(ts)] start ${m} ${version}"
        set +e
        if [[ -n "${version}" ]]; then
            HPC_WRF_VERSION=${WRF_VERSION} ./hpc_build.sh -p "${PREFIX}" -m "${m}" -M "${version}"
        else
            HPC_WRF_VERSION=${WRF_VERSION} ./hpc_build.sh -p "${PREFIX}" -m "${m}"
        fi
        rc=$?
        set -e
        echo "[$(ts)] end ${m} rc=${rc}"
        if (( rc != 0 )); then
            echo "failed-${m}" > "${STAGE_FILE}"
            echo "[$(ts)] see $(builder_log) for the first error; fix it and rerun start (finished modules are skipped)"
            return "${rc}"
        fi
    done
    echo verifying > "${STAGE_FILE}"
    local report
    # created exclusively, so a file planted under the same name in the shared log dir is not reused
    report=$(mktemp --suffix=.log "${LOG_DIR}/wrf-verify-$(id -un)-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
    if PREFIX="${PREFIX}" REPORT="${report}" "${PREFIX}/scripts/wrf_verify.sh" > /dev/null 2>&1; then
        echo done > "${STAGE_FILE}"
    else
        echo verify-failed > "${STAGE_FILE}"
    fi
    echo "[$(ts)] verification report ${report}: $(grep -E '^(PASSED|FAILURES)=' "${report}" | tr '\n' ' ')"
}

case "${CMD}" in
    start)
        preflight
        sudo install -d -o "$(id -un)" -m 0755 "${LOG_DIR}"
        not_running
        export PREFIX HPC_BUILDER_DIR BUILDER_COMMIT WRF_VERSION WPS_VERSION WRFDA_VERSION OBSGRID_VERSION MODULES HPC_BUILD_WORKDIR
        echo starting > "${STAGE_FILE}"
        nohup setsid bash -c "$(declare -f ts builder_log private_dir run_build); RUN_LOG='${RUN_LOG}' STAGE_FILE='${STAGE_FILE}' LOG_DIR='${LOG_DIR}' run_build" \
            > /dev/null 2>&1 < /dev/null &
        record_pid $!
        echo "started pid $! on $(hostname -s) at $(ts)"
        echo "progress: $0 status    log: ${RUN_LOG}"
        ;;
    run)
        preflight
        sudo install -d -o "$(id -un)" -m 0755 "${LOG_DIR}"
        not_running
        record_pid $$
        echo starting > "${STAGE_FILE}"
        echo "building in the foreground on $(hostname -s); log: ${RUN_LOG}"
        run_build
        echo "stage: $(cat "${STAGE_FILE}")"
        [[ "$(cat "${STAGE_FILE}")" == done ]]
        ;;
    status)
        pid=$(running_pid)
        echo "stage: $(cat "${STAGE_FILE}" 2>/dev/null || echo not-started)   running: ${pid:-no}"
        [[ -n "${pid}" ]] || [[ ! -s "${PID_FILE}" ]] || echo "last build: $(cat "${PID_FILE}")"
        [[ -f "${RUN_LOG}" ]] && tail -n 8 "${RUN_LOG}"
        bl=$(builder_log)
        if [[ -n "${bl}" ]]; then
            echo "--- ${bl}"
            { grep -E '^zzz|^ERROR' "${bl}" || true; } | { grep -v 'sha256 ok' || true; } | tail -n 4
        fi
        ;;
    verify)
        # After a failed acceptance check has been fixed (for example the ownership of PREFIX),
        # rerunning verify is enough: a pass without extra arguments turns the stage verify-failed
        # into done. wrf_verify.sh runs with this user's sudo rights, so it is only started when
        # PREFIX, ${PREFIX}/scripts and the build paths below PREFIX pass the same checks as before a
        # build (check_prefix_content). Nothing is created.
        [[ -d "${PREFIX}" && ! -L "${PREFIX}" ]] || die "PREFIX=${PREFIX} is not a directory (or is a symlink)"
        bad=$(prefix_chain_ok "$(cd "${PREFIX}" && pwd -P)") ||
            die "${bad} (PREFIX=${PREFIX} or above) must belong to root and not be group/world writable (no sticky bit on PREFIX itself); not running ${PREFIX}/scripts/wrf_verify.sh. Fix: sudo chown root:root ${bad} && sudo chmod go-w,a-t ${bad}"
        for f in "${PREFIX}/scripts" "${PREFIX}/scripts/wrf_verify.sh"; do
            [[ ! -L "${f}" ]] && read -r uid mode < <(stat -c '%u %A' -- "${f}" 2>/dev/null) &&
                [[ "${uid}" == 0 && "${mode:5:1}" != w && "${mode:8:1}" != w ]] ||
                die "${f} is missing, a symlink, or does not belong to root or is group/world writable; not running it. Fix: sudo chown -R root:root ${PREFIX}/scripts && sudo chmod -R go-w ${PREFIX}/scripts"
        done
        # wrf_verify.sh sources env.sh, compiler.sh and mpi_settings.sh from the same directory
        bad=$(find "${PREFIX}/scripts/" -mindepth 1 \( -type l -o ! -user 0 -o -perm -g+w -o -perm -o+w \) -print -quit 2>/dev/null)
        [[ -z "${bad}" ]] ||
            die "${bad} is a symlink, does not belong to root or is group/world writable; not running ${PREFIX}/scripts/wrf_verify.sh. Fix: sudo chown -R root:root ${PREFIX}/scripts && sudo chmod -R go-w ${PREFIX}/scripts"
        # wrf_verify.sh also runs the stack's executables (ldd, mpirun) from ${PREFIX}/aarch64:
        # the same content check as before a build (it only reads, nothing is created)
        check_prefix_content
        rc=0
        env PREFIX="${PREFIX}" "${PREFIX}/scripts/wrf_verify.sh" "${@:2}" || rc=$?
        if (( rc == 0 && $# == 1 )) && [[ "$(cat "${STAGE_FILE}" 2>/dev/null)" == verify-failed ]]; then
            if echo "done" 2>/dev/null > "${STAGE_FILE}"; then
                echo "stage: verify-failed -> done"
            else
                echo "verification passed; ${STAGE_FILE} is not writable by $(id -un), stage left at verify-failed" >&2
            fi
        fi
        exit "${rc}"
        ;;
    *)
        sed -n '2,36p' "$0"; exit 2 ;;
esac
