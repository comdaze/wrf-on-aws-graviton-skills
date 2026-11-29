#!/usr/bin/env bash
# One entry point for a full build on FSx for Lustre, safe to rerun after a failure:
#   1. sources  fetch and SHA256-check every archive (fails fast before any compile)
#   2. deps     Arm GNU toolchain into PREFIX, then zlib/libpng/JasPer/Open MPI/HDF5/PnetCDF/NetCDF
#   3. WRF, WRFDA and OBSGRID in parallel
#   4. WPS once WRF has produced wrf.exe and real.exe
# Components whose version stamp and artifacts already verify are skipped by build.sh.
# Run it in the background, e.g.
#   nohup setsid ./control-build.sh > /dev/null 2>&1 &
# and follow ${PREFIX}/build-stage and ${PREFIX}/logs/control-build.log.
set -Eeuo pipefail

WRF_VERSION=${WRF_VERSION:-4.6.0}
PREFIX=${PREFIX:-/fsx/wrf-stack/${WRF_VERSION}}
PROJECT=${PROJECT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
WORKSPACE=${WORKSPACE:-${HOME}/wrf-stack-build-${WRF_VERSION}}
BUILD=${PROJECT}/build.sh
findmnt -t lustre /fsx >/dev/null 2>&1 || { echo "ERROR: /fsx is not mounted as Lustre; refusing to build" >&2; exit 2; }
case "${PREFIX}" in
    /fsx/*) ;;
    *) echo "ERROR: PREFIX must be under the Lustre mount /fsx, got: ${PREFIX}" >&2; exit 2 ;;
esac
[[ -x "${BUILD}" ]] || { echo "ERROR: ${BUILD} is missing or not executable" >&2; exit 2; }

CONTROL_DIR=${PREFIX}/.control
LOG_DIR=${PREFIX}/logs
STAGE_FILE=${PREFIX}/build-stage
mkdir -p "${CONTROL_DIR}" "${LOG_DIR}"

# One driver per PREFIX at a time.
exec 8>"${CONTROL_DIR}/control-build.lock"
flock -n 8 || { echo "ERROR: another control-build.sh is already running for ${PREFIX}" >&2; exit 3; }
echo $$ > "${CONTROL_DIR}/control-build.pid"
exec > >(tee -a "${LOG_DIR}/control-build.log") 2>&1

log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
stage() { printf '%s\n' "$1" > "${STAGE_FILE}"; log "stage=$1"; }

# Split cores between the parallel WRF and WRFDA builds, bounded by memory (about 2 GiB
# per compile job). OBSGRID compiles serially and WPS has no parallel make.
cpu_total=$(nproc)
mem_jobs=$(( $(awk '/MemAvailable:/{print $2}' /proc/meminfo) / 2097152 ))
total=${JOBS_TOTAL:-$(( cpu_total < mem_jobs ? cpu_total : mem_jobs ))}
(( total < 2 )) && total=2
WRF_JOBS=${WRF_JOBS:-$(( total * 3 / 8 ))}
(( WRF_JOBS < 1 )) && WRF_JOBS=1
(( WRF_JOBS > 32 )) && WRF_JOBS=32
WRFDA_JOBS=${WRFDA_JOBS:-${WRF_JOBS}}
log "prefix=${PREFIX} workspace=${WORKSPACE} cpus=${cpu_total} jobs: wrf=${WRF_JOBS} wrfda=${WRFDA_JOBS} obsgrid=1 wps=1"

run_build() {
    local target=$1 jobs=$2
    env PREFIX="${PREFIX}" WORKSPACE="${WORKSPACE}" JOBS="${jobs}" "${BUILD}" "${target}" \
        > "${LOG_DIR}/${target}-driver.log" 2>&1
}

stage fetching-sources
if ! run_build sources "${total}"; then
    stage source-fetch-failed
    log "ERROR: source fetch failed, see ${LOG_DIR}/sources-driver.log"
    exit 10
fi

stage building-toolchain-and-dependencies
if ! run_build deps "${JOBS:-$(( total > 32 ? 32 : total ))}"; then
    stage dependency-build-failed
    log "ERROR: toolchain or dependency build failed, see ${LOG_DIR}/deps-driver.log"
    exit 11
fi

stage launching-wrf-wrfda-obsgrid
run_build wrf "${WRF_JOBS}" &
wrf_pid=$!
run_build wrfda "${WRFDA_JOBS}" &
wrfda_pid=$!
run_build obsgrid 1 &
obsgrid_pid=$!
printf 'wrf=%s\nwrfda=%s\nobsgrid=%s\n' "${wrf_pid}" "${wrfda_pid}" "${obsgrid_pid}" > "${CONTROL_DIR}/component.pids"
log "started wrf=${wrf_pid} wrfda=${wrfda_pid} obsgrid=${obsgrid_pid}"

set +e
wait "${wrf_pid}"
wrf_rc=$?
set -e

wps_pid=
if [[ ${wrf_rc} -eq 0 && -x "${PREFIX}/WRF/main/wrf.exe" && -x "${PREFIX}/WRF/main/real.exe" ]]; then
    stage wrf-complete-building-wps
    run_build wps 1 &
    wps_pid=$!
    echo "wps=${wps_pid}" >> "${CONTROL_DIR}/component.pids"
    log "started wps=${wps_pid} with WRF_DIR=${PREFIX}/WRF"
else
    stage wrf-failed-wps-not-started
    log "WRF failed rc=${wrf_rc}; WPS was not started"
fi

set +e
wait "${wrfda_pid}"; wrfda_rc=$?
wait "${obsgrid_pid}"; obsgrid_rc=$?
if [[ -n "${wps_pid}" ]]; then wait "${wps_pid}"; wps_rc=$?; else wps_rc=99; fi
set -e

log "results wrf=${wrf_rc} wrfda=${wrfda_rc} obsgrid=${obsgrid_rc} wps=${wps_rc}"
if [[ ${wrf_rc} -eq 0 && ${wrfda_rc} -eq 0 && ${obsgrid_rc} -eq 0 && ${wps_rc} -eq 0 ]]; then
    stage component-builds-complete
    exit 0
fi
stage component-build-failed
log "rerun control-build.sh after fixing the failed component; verified components are skipped"
exit 20
