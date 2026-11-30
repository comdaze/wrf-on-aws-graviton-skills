#!/usr/bin/env bash
# Run a public WRF validation case with the shared stack under PREFIX.
#
#   run-case.sh matthew   <workdir>   Hurricane Matthew (NCAR tutorial, GFS 1 deg, 27 km, 48 h):
#                                     geogrid, ungrib, metgrid, real.exe, wrf.exe
#   run-case.sh conus12km <workdir>   NCAR CONUS 12 km benchmark (v4.4 inputs, 12 h, 600 steps):
#                                     wrf.exe only, reports the mean time per step
#
# Inside a Slurm job it uses the job's tasks (mpirun picks them up); outside Slurm set NP.
# Environment:
#   PREFIX     stack prefix (default /fsx); the stack is loaded with ${PREFIX}/scripts/env.sh 0 0
#   WRF_DATA   staged data (default /fsx/wrf-data), see stage-data.sh. Each case directory must
#              carry the .staged-from marker of stage-data.sh and belong to root or this user,
#              with no group/world-writable files and no writable (non-sticky) directory above it
#   NP         MPI ranks for wrf.exe outside Slurm (default: number of cores)
#   WPS_NP     MPI ranks for geogrid/metgrid (default 2); REAL_NP for real.exe (default 4)
#   WRF_VERSION / WPS_VERSION   default: newest installed
# The result is written to <workdir>/result.txt; exit status 0 only when wrf.exe reports
# SUCCESS COMPLETE.
set -Eeuo pipefail

CASE=${1:-}
WORK=${2:-}
[[ "${CASE}" =~ ^(matthew|conus12km)$ && -n "${WORK}" ]] || { sed -n '2,19p' "$0"; exit 2; }
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
PREFIX=${PREFIX:-/fsx}
WRF_DATA=${WRF_DATA:-/fsx/wrf-data}
WPS_NP=${WPS_NP:-2}
REAL_NP=${REAL_NP:-4}

log() { echo "[$(TZ=${TZ:-Asia/Shanghai} date '+%F %T %Z')] $*"; }
die() { log "ERROR: $*"; exit 1; }
# 0 when every directory from $1 up to / belongs to root or this user and is not writable by
# others unless it has the sticky bit (like a 1777 /fsx): then nobody else can swap entries in it.
safe_dir_chain() {
    local d=$1 uid mode
    while :; do
        read -r uid mode < <(stat -c '%u %A' -- "${d}" 2>/dev/null) || return 1
        [[ "${uid}" == 0 || "${uid}" == "$(id -u)" ]] || return 1
        [[ ( "${mode:0:1}" == d && "${mode:9:1}" == t ) || ( "${mode:5:1}" != w && "${mode:8:1}" != w ) ]] || return 1
        [[ "${d}" == / ]] && return 0
        d=$(dirname -- "${d}")
    done
}

# Shared input data is read by this user's jobs; it must be data that only root or this user can
# change. $1 is a directory unpacked by stage-data.sh from archive $2: it has the .staged-from
# marker stage-data.sh writes, it and every directory above it pass safe_dir_chain, and nothing
# in it is group/world writable or belongs to another user. Prints the physical path.
checked_data_dir() {
    local dir=$1 archive=$2 real bad
    [[ -d "${dir}" && ! -L "${dir}" ]] || { log "ERROR: ${dir} is missing or a symlink; run stage-data.sh stage" >&2; return 1; }
    real=$(cd "${dir}" && pwd -P) || return 1
    # the data directory itself: no sticky-bit exception (others could still add entries to it)
    [[ -z "$(find "${real}" -maxdepth 0 \( -perm -g+w -o -perm -o+w \) -print 2>/dev/null)" ]] ||
        { log "ERROR: ${dir} is group/world writable (a sticky bit is not enough: others could add files); chmod go-w it or stage it again" >&2; return 1; }
    [[ -f "${real}/.staged-from" && ! -L "${real}/.staged-from" ]] &&
        grep -qxE "[0-9a-f]{64}  ${archive//./\\.}" "${real}/.staged-from" ||
        { log "ERROR: ${dir} has no .staged-from marker for ${archive}; stage it with stage-data.sh stage" >&2; return 1; }
    safe_dir_chain "${real}" ||
        { log "ERROR: ${dir} or a directory above it can be changed by other users; stage the data yourself, or have an administrator stage it and chown -R root:root it" >&2; return 1; }
    bad=$(find "${real}/" -type l -print -quit 2>/dev/null)
    [[ -z "${bad}" ]] || { log "ERROR: ${bad} is a symlink; data directories must not contain symlinks; remove ${dir} and stage it again" >&2; return 1; }
    [[ -z "$(find "${real}/" \( -perm -g+w -o -perm -o+w -o \( ! -user 0 ! -user "$(id -u)" \) \) -print -quit 2>/dev/null)" ]] ||
        { log "ERROR: ${dir} holds group/world-writable files or files of other users; stage the data yourself, or have an administrator stage it and chown -R root:root it" >&2; return 1; }
    echo "${real}"
}

# env.sh is sourced into this shell: it must be a regular file of root or this user that others
# cannot write, in a directory chain nobody else can change.
envsh=${PREFIX}/scripts/env.sh
[[ -f "${envsh}" && ! -L "${envsh}" ]] || die "${envsh} is missing or not a regular file"
read -r env_uid env_mode < <(stat -c '%u %A' -- "${envsh}") || die "cannot stat ${envsh}"
[[ ( "${env_uid}" == 0 || "${env_uid}" == "$(id -u)" ) && "${env_mode:5:1}" != w && "${env_mode:8:1}" != w ]] ||
    die "${envsh} must belong to root or $(id -un) and not be group/world writable; not sourcing it"
safe_dir_chain "$(cd "$(dirname "${envsh}")" && pwd -P)" ||
    die "$(dirname "${envsh}") or a directory above it can be changed by other users; not sourcing ${envsh}"
# env.sh in turn sources compiler.sh and mpi_settings.sh from the same directory
bad=$(find "${PREFIX}/scripts/" -mindepth 1 \( -type l -o \( ! -user 0 ! -user "$(id -u)" \) -o -perm -g+w -o -perm -o+w \) -print -quit 2>/dev/null)
[[ -z "${bad}" ]] || die "${bad} is a symlink, belongs to another user or is group/world writable; not sourcing ${envsh}"
set +eu
# shellcheck disable=SC1091
source "${PREFIX}/scripts/env.sh" 0 0 > /dev/null 2>&1
set -eu
command -v mpirun > /dev/null || die "${PREFIX}/scripts/env.sh 0 0 did not load an MPI"
STACK=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}
newest() { ls -d "$1"-* 2>/dev/null | sed "s|^$1-||" | sort -V | tail -n1 || true; }
WRF_VERSION=${WRF_VERSION:-$(newest "${STACK}/WRF")}
WRF_DIR=${STACK}/WRF-${WRF_VERSION}
WPS_VERSION=${WPS_VERSION:-$(newest "${WRF_DIR}/WPS")}
WPS_DIR=${WRF_DIR}/WPS-${WPS_VERSION}
[[ -x "${WRF_DIR}/main/wrf.exe" ]] || die "no wrf.exe under ${WRF_DIR}"

if [[ -n "${SLURM_JOB_ID:-}" ]]; then
    NP=${SLURM_NTASKS:?run the job with --ntasks or --ntasks-per-node}
    WHERE="Slurm job ${SLURM_JOB_ID}, ${SLURM_JOB_NUM_NODES} node(s): ${SLURM_JOB_NODELIST}"
    MPIRUN_WRF=(mpirun)
else
    NP=${NP:-$(nproc)}
    WHERE="$(hostname -s), no Slurm"
    MPIRUN_WRF=(mpirun -np "${NP}")
fi
BIND=(--bind-to core --map-by core)
if grep -qs 'opt_profile=fast' "${STACK}/.build-info"; then
    ulimit -s unlimited 2>/dev/null || die "stack built with HPC_OPT_PROFILE=fast needs ulimit -s unlimited (node-bootstrap.sh --stack-unlimited)"
fi
export OMP_NUM_THREADS=1
# The case runs inside WORK: it must be this user's own directory, not one somebody else
# prepared (namelists and results are written there, and the binaries run with it as cwd).
# The checks run after cd, on the directory actually entered.
[[ "${WORK}" == /* ]] || WORK="$(pwd)/${WORK}"
mkdir -p "$(dirname "${WORK}")" || die "cannot create $(dirname "${WORK}") (a shared parent such as /fsx/wrf-runs must exist, e.g. sudo install -d -m 1777 /fsx/wrf-runs)"
parent_real=$(cd "$(dirname "${WORK}")" && pwd -P)
[[ -L "${WORK}" ]] && die "${WORK} is a symlink; choose another WORKDIR"
mkdir -m 0755 "${WORK}" 2>/dev/null || true
cd "${WORK}" || die "cannot enter ${WORK}"
here=$(pwd -P)
[[ "${here}" == "${parent_real}/$(basename "${WORK}")" ]] || die "${WORK} resolves to ${here}; choose another WORKDIR"
[[ "$(stat -c %u .)" == "$(id -u)" ]] || die "${WORK} is not owned by $(id -un); choose another WORKDIR"
safe_dir_chain "$(dirname "${here}")" || die "a directory above ${WORK} can be changed by other users; use a WORKDIR under a directory of your own"
[[ -z "$(find . -mindepth 1 ! -user "$(id -u)" -print -quit)" ]] || die "${WORK} contains files of other users"
log "case=${CASE} wrf=${WRF_DIR} ranks=${NP} on ${WHERE}"
log "stack limit $(ulimit -s), profile $(grep -oE 'wrf-[0-9.]+ .*opt_profile=[a-z]+' "${STACK}/.build-info" 2>/dev/null | grep -oE 'opt_profile=[a-z]+' | tail -n1 || echo unknown)"

link_run_tables() {
    local f
    for f in "${WRF_DIR}"/run/*; do
        case "$(basename "${f}")" in namelist.input|*.exe) ;; *) [[ -e "$(basename "${f}")" ]] || ln -s "${f}" . ;; esac
    done
}

mean_step() {   # mean of "Timing for main" without the first step
    awk '/Timing for main/ {n++; if (n > 1) {s += $(NF-2); m++}} END {if (m) printf "steps=%d mean_step_s=%.4f", n, s/m}' "$1"
}

run_matthew() {
    local data geog
    data=$(checked_data_dir "${WRF_DATA}/matthew" matthew_1deg.tar.gz) || die "Matthew data under ${WRF_DATA} cannot be used"
    geog=$(checked_data_dir "${WRF_DATA}/WPS_GEOG_LOW_RES" geog_low_res_mandatory.tar.gz) || die "WPS static data under ${WRF_DATA} cannot be used"
    [[ -n "$(ls "${data}"/fnl_*.grib2 2>/dev/null)" ]] || die "Matthew data missing under ${WRF_DATA}; run stage-data.sh"
    [[ -x "${WPS_DIR}/geogrid.exe" ]] || die "no WPS under ${WPS_DIR}"
    mkdir -p wps run
    (
        cd wps
        cat > namelist.wps <<EOF
&share
 wrf_core = 'ARW', max_dom = 1,
 start_date = '2016-10-06_00:00:00', end_date = '2016-10-08_00:00:00',
 interval_seconds = 21600,
/
&geogrid
 parent_id = 1, parent_grid_ratio = 1, i_parent_start = 1, j_parent_start = 1,
 e_we = 91, e_sn = 100, geog_data_res = 'lowres', dx = 27000, dy = 27000,
 map_proj = 'mercator', ref_lat = 28.00, ref_lon = -75.00,
 truelat1 = 30.0, truelat2 = 60.0, stand_lon = -75.0,
 geog_data_path = '${geog}',
 opt_geogrid_tbl_path = '${WPS_DIR}/geogrid/',
/
&ungrib
 out_format = 'WPS', prefix = 'FILE',
/
&metgrid
 fg_name = 'FILE', opt_metgrid_tbl_path = '${WPS_DIR}/metgrid/',
/
EOF
        log "geogrid.exe (${WPS_NP} ranks)"
        mpirun -np "${WPS_NP}" "${WPS_DIR}/geogrid.exe" > geogrid.out 2>&1
        ln -sf "${WPS_DIR}/ungrib/Variable_Tables/Vtable.GFS" Vtable
        "${WPS_DIR}/link_grib.csh" "${data}/fnl_"
        log "ungrib.exe (serial)"
        "${WPS_DIR}/ungrib.exe" > ungrib.out 2>&1
        log "metgrid.exe (${WPS_NP} ranks)"
        mpirun -np "${WPS_NP}" "${WPS_DIR}/metgrid.exe" > metgrid.out 2>&1
        [[ $(grep -l 'Successful completion' geogrid.out ungrib.out metgrid.out | wc -l) -eq 3 ]] || die "WPS did not complete, see ${WORK}/wps/*.out"
        [[ $(ls met_em.d01.* | wc -l) -eq 9 ]] || die "expected 9 met_em files"
    )
    cd run
    ln -sf ../wps/met_em.d01.* .
    link_run_tables
    python3 "${HERE}/make_namelist.py" "${WRF_DIR}/test/em_real/namelist.input" namelist.input met_em.d01.2016-10-06_00:00:00.nc
    log "real.exe (${REAL_NP} ranks)"
    mpirun -np "${REAL_NP}" "${BIND[@]}" "${WRF_DIR}/main/real.exe" > real.out 2>&1 || true
    grep -q 'SUCCESS COMPLETE REAL_EM' rsl.error.0000 || die "real.exe failed, see ${WORK}/run/rsl.error.0000"
    mkdir -p real-rsl && mv rsl.* real-rsl/
    log "wrf.exe (${NP} ranks)"
    local t0=${SECONDS}
    "${MPIRUN_WRF[@]}" "${BIND[@]}" "${WRF_DIR}/main/wrf.exe" > wrf.out 2>&1 || true
    local wall=$((SECONDS - t0))
    grep -q 'SUCCESS COMPLETE WRF' rsl.error.0000 || die "wrf.exe failed, see ${WORK}/run/rsl.error.0000 and wrf.out"
    echo "case=matthew ranks=${NP} wall_s=${wall} $(mean_step rsl.error.0000) wrfout=$(ls wrfout_d01_* | wc -l)" > "${WORK}/result.txt"
}

run_conus12km() {
    local src
    src=$(checked_data_dir "${WRF_DATA}/v4.4_bench_conus12km" v4.4_bench_conus12km.tar.gz) || die "CONUS 12 km data under ${WRF_DATA} cannot be used"
    [[ -f "${src}/wrfinput_d01" ]] || die "CONUS 12 km data missing under ${WRF_DATA}; run stage-data.sh --with-conus12km"
    mkdir -p run
    cd run
    ln -sf "${src}/wrfinput_d01" "${src}/wrfbdy_d01" .
    local f
    for f in "${src}"/*.dat; do ln -sf "${f}" .; done
    # compute only: history once at the end, no restart file
    sed -E -e 's/^( *history_interval_m *=).*/\1 720,/' -e 's/^( *restart_interval *=).*/\1 7200,/' "${src}/namelist.input" > namelist.input
    link_run_tables
    log "wrf.exe (${NP} ranks)"
    local t0=${SECONDS}
    "${MPIRUN_WRF[@]}" "${BIND[@]}" "${WRF_DIR}/main/wrf.exe" > wrf.out 2>&1 || true
    local wall=$((SECONDS - t0))
    grep -q 'SUCCESS COMPLETE WRF' rsl.error.0000 || die "wrf.exe failed, see ${WORK}/run/rsl.error.0000 and wrf.out"
    echo "case=conus12km ranks=${NP} wall_s=${wall} $(mean_step rsl.error.0000)" > "${WORK}/result.txt"
}

"run_${CASE}"
log "$(cat "${WORK}/result.txt")"
