#!/usr/bin/env bash
set -Eeuo pipefail

WRF_VERSION=${WRF_VERSION:-4.6.0}
PREFIX=${PREFIX:-/fsx/wrf-stack/${WRF_VERSION}}
ARM_GNU_VERSION=${ARM_GNU_VERSION:-13.2.0}
findmnt -t lustre /fsx >/dev/null 2>&1 || { echo "FAIL: /fsx is not mounted as Lustre" >&2; exit 1; }
if [[ "${WRF_VERIFY_CLEAN:-0}" != 1 ]]; then
    exec env -i \
        HOME="${HOME:-/root}" \
        PATH=/usr/local/bin:/usr/bin:/bin \
        WRF_VERSION="${WRF_VERSION}" PREFIX="${PREFIX}" ARM_GNU_VERSION="${ARM_GNU_VERSION}" \
        ${REPORT:+REPORT="${REPORT}"} \
        WRF_VERIFY_CLEAN=1 \
        bash --noprofile --norc "$0" "$@"
fi

SMOKE_DIR=
usage() { echo "usage: $0 [--smoke <case_dir>]   (case_dir: small real/wrf case with namelist.input and met_em.d01.*)"; }
while [[ $# -gt 0 ]]; do
    case "$1" in
        --smoke) [[ $# -ge 2 ]] || { usage >&2; exit 2; }; SMOKE_DIR=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

source "${PREFIX}/env.sh"
VERIFY_DIR=/tmp/wrf-stack-verify-${UID}
REPORT=${REPORT:-${PREFIX}/logs/acceptance-$(date -u +%Y%m%dT%H%M%SZ).log}
mkdir -p "${VERIFY_DIR}" "$(dirname "${REPORT}")"
exec > >(tee "${REPORT}") 2>&1

failures=0
passes=0
warnings=0
not_verified_count=0
pass() { echo "PASS: $*"; passes=$((passes + 1)); }
fail() { echo "FAIL: $*"; failures=$((failures + 1)); }
warn() { echo "WARN: $*"; warnings=$((warnings + 1)); }
# A case that could not run (missing data) is counted separately and is not a failure.
not_verified() { echo "NOT_VERIFIED: $*"; not_verified_count=$((not_verified_count + 1)); }

# Open MPI refuses to run as root unless told otherwise.
if [[ ${EUID} -eq 0 ]]; then
    export OMPI_ALLOW_RUN_AS_ROOT=1 OMPI_ALLOW_RUN_AS_ROOT_CONFIRM=1
    warn "running as root: mpirun allowed with OMPI_ALLOW_RUN_AS_ROOT; run as ec2-user instead for a realistic check"
fi

check_library_origins() {
    local label=$1 binary=$2 ldd_out path
    ldd_out=$(ldd "${binary}" 2>&1 || true)
    echo "${ldd_out}"
    if grep -q 'not found' <<< "${ldd_out}"; then
        fail "${label} has missing shared libraries"
    else
        pass "${label} has no missing shared libraries"
    fi
    while read -r path; do
        [[ -z "${path}" ]] && continue
        case "${path}" in
            ${PREFIX}/*|/lib64/*|/usr/lib64/*|/lib/*|/usr/lib/*) ;;
            *) fail "${label} resolves outside PREFIX or system library directories: ${path}" ;;
        esac
    done < <(awk '/=> \// {print $3} /^\// {print $1}' <<< "${ldd_out}" | sort -u)
    if grep -E '/home/|/opt/arm|/opt/amazon/openmpi|/fsx/aarch64/' <<< "${ldd_out}"; then
        fail "${label} contains a forbidden build-host runtime dependency"
    else
        pass "${label} has no HOME, /opt/arm, /opt/amazon/openmpi, or old /fsx/aarch64 dependency"
    fi
}

# ldd only shows where libraries resolve today. An RPATH entry that points outside PREFIX is
# a latent dependency: it starts to win as soon as that directory exists on some node.
check_rpaths() {
    local label=$1 file entry bad=0
    shift
    for file in "$@"; do
        while IFS= read -r entry; do
            [[ -z "${entry}" ]] && continue
            case "${entry}" in
                ${PREFIX}/*|'$ORIGIN'*) ;;
                *) echo "  ${file}: ${entry}"; bad=1 ;;
            esac
        done < <(readelf -d "${file}" 2>/dev/null | sed -nE 's/.*\((RPATH|RUNPATH)\).*\[(.*)\]/\2/p' | tr ':' '\n')
    done
    if (( bad )); then fail "${label}: RPATH/RUNPATH entries outside PREFIX (listed above)"; else pass "${label}: every RPATH/RUNPATH entry is under PREFIX"; fi
}

check_exe() {
    local label=$1 path=$2
    if [[ ! -x "${path}" ]]; then fail "${label} missing: ${path}"; return; fi
    pass "${label}: ${path}"
    file "${path}"
    readelf -h "${path}" | grep -E 'Class:|Machine:' || true
    check_library_origins "${label}" "${path}"
    if [[ -L "${path}" ]]; then
        local target
        target=$(readlink -f "${path}")
        [[ "${target}" == ${PREFIX}/* ]] && pass "${label} symlink stays under PREFIX" || fail "${label} symlink escapes PREFIX: ${target}"
    fi
}

find_exe() {
    local root=$1 name=$2
    find "${root}" -type f -name "${name}" -perm -111 -print -quit 2>/dev/null || true
}

echo "=== CLEAN-SHELL ENVIRONMENT ==="
echo "WRF_VERIFY_CLEAN=${WRF_VERIFY_CLEAN}"
echo "PREFIX=${PREFIX}"
env | sort
echo "=== HOST ==="
date -u +%Y-%m-%dT%H:%M:%SZ
hostname -f
uname -a
nproc
free -h
df -h "${PREFIX}"

echo "=== TOOLCHAIN ==="
"${CC}" --version | head -n1
"${FC}" --version | head -n1
"${MPICC}" --showme:version
"${MPICC}" --showme:command
"${MPIFC}" --showme:command
"${WRF_STACK_DEPS}/bin/mpirun" --version | head -n3
"${WRF_STACK_DEPS}/bin/h5fc" -showconfig | grep -E 'HDF5 Version|Fortran Compiler|Parallel HDF5' || true
"${WRF_STACK_DEPS}/bin/pnetcdf-config" --version
"${WRF_STACK_DEPS}/bin/nc-config" --version
"${WRF_STACK_DEPS}/bin/nf-config" --version

if "${MPICC}" --showme:command | grep -F "${ARM_GNU_ROOT}" >/dev/null && "${MPIFC}" --showme:command | grep -F "${ARM_GNU_ROOT}" >/dev/null; then
    pass "MPI wrappers use the Arm GNU compiler under PREFIX"
else
    fail "MPI wrappers do not use the Arm GNU compiler under PREFIX"
fi
if "${MPICC}" --showme:command | grep -E '/home/|/opt/amazon|/fsx/aarch64' >/dev/null; then
    fail "MPI wrapper references a build-host-only path"
else
    pass "MPI wrapper is independent of HOME, /opt/amazon, and old /fsx/aarch64 paths"
fi

echo "=== COMMAND RESOLUTION ==="
for tool in gcc gfortran mpirun mpif90 wrf.exe; do
    resolved=$(command -v "${tool}" || true)
    if [[ -z "${resolved}" ]]; then
        fail "${tool} not found on PATH"
    elif [[ "${resolved}" == "${PREFIX}"/* ]]; then
        pass "${tool} resolves under PREFIX: ${resolved}"
    else
        fail "${tool} resolves outside PREFIX: ${resolved}"
    fi
done

echo "=== MPI TWO-RANK TEST ==="
cat > "${VERIFY_DIR}/mpi_hello.c" <<'SRC'
#include <mpi.h>
#include <stdio.h>
int main(int argc, char **argv) {
    int rank, size;
    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);
    printf("rank=%d size=%d\n", rank, size);
    MPI_Finalize();
    return size == 2 ? 0 : 2;
}
SRC
"${MPICC}" "${VERIFY_DIR}/mpi_hello.c" -o "${VERIFY_DIR}/mpi_hello"
mpi_out=$("${WRF_STACK_DEPS}/bin/mpirun" -np 2 "${VERIFY_DIR}/mpi_hello" | sort)
echo "${mpi_out}"
[[ $(grep -c 'size=2' <<< "${mpi_out}") -eq 2 ]] && pass "Open MPI two-rank execution" || fail "Open MPI two-rank execution"

echo "=== NETCDF FORTRAN WRITE/READ TEST ==="
cat > "${VERIFY_DIR}/netcdf_test.f90" <<'SRC'
program netcdf_test
  use netcdf
  implicit none
  integer, parameter :: n = 3
  integer :: ncid, dimid, vid_i, vid_x, i
  integer, dimension(n) :: ivals = (/ 4, 6, 10 /), iread
  double precision, dimension(n) :: xvals = (/ 1.5d0, -2.25d0, 3.125d0 /), xread
  ! write known values
  call chk(nf90_create('netcdf_test.nc', NF90_CLOBBER, ncid), 1)
  call chk(nf90_def_dim(ncid, 'n', n, dimid), 2)
  call chk(nf90_def_var(ncid, 'ivals', NF90_INT, dimid, vid_i), 3)
  call chk(nf90_def_var(ncid, 'xvals', NF90_DOUBLE, dimid, vid_x), 3)
  call chk(nf90_enddef(ncid), 4)
  call chk(nf90_put_var(ncid, vid_i, ivals), 5)
  call chk(nf90_put_var(ncid, vid_x, xvals), 5)
  call chk(nf90_close(ncid), 6)
  ! reopen and compare every element
  call chk(nf90_open('netcdf_test.nc', NF90_NOWRITE, ncid), 7)
  call chk(nf90_inq_varid(ncid, 'ivals', vid_i), 8)
  call chk(nf90_inq_varid(ncid, 'xvals', vid_x), 8)
  call chk(nf90_get_var(ncid, vid_i, iread), 9)
  call chk(nf90_get_var(ncid, vid_x, xread), 9)
  call chk(nf90_close(ncid), 6)
  do i = 1, n
    if (iread(i) /= ivals(i)) then
      print *, 'MISMATCH ivals(', i, ') wrote', ivals(i), 'read', iread(i)
      call exit(10)
    end if
    if (xread(i) /= xvals(i)) then
      print *, 'MISMATCH xvals(', i, ') wrote', xvals(i), 'read', xread(i)
      call exit(11)
    end if
  end do
contains
  subroutine chk(status, code)
    integer, intent(in) :: status, code
    if (status /= nf90_noerr) then
      print *, 'netCDF error: ', trim(nf90_strerror(status))
      call exit(code)
    end if
  end subroutine chk
end program netcdf_test
SRC
(
    cd "${VERIFY_DIR}"
    rm -f netcdf_test.nc
    "${FC}" $("${WRF_STACK_DEPS}/bin/nf-config" --fflags) netcdf_test.f90 -o netcdf_test $("${WRF_STACK_DEPS}/bin/nf-config" --flibs)
    ./netcdf_test
    # Independent check: parse the ncdump data section and compare with the written values.
    dump=$("${WRF_STACK_DEPS}/bin/ncdump" netcdf_test.nc)
    echo "${dump}"
    got_i=$(sed -n '/^data:/,$p' <<< "${dump}" | tr -d ' \n' | grep -oE 'ivals=[^;]*;')
    got_x=$(sed -n '/^data:/,$p' <<< "${dump}" | tr -d ' \n' | grep -oE 'xvals=[^;]*;')
    [[ "${got_i}" == "ivals=4,6,10;" ]] || { echo "ncdump ivals mismatch: ${got_i}"; exit 1; }
    [[ "${got_x}" == "xvals=1.5,-2.25,3.125;" ]] || { echo "ncdump xvals mismatch: ${got_x}"; exit 1; }
) && pass "NetCDF-Fortran write, read-back and ncdump values match" || fail "NetCDF-Fortran write/read-back/ncdump value check"

echo "=== REQUIRED EXECUTABLES ==="
check_exe "WRF wrf.exe (MPI dmpar)" "${WRF_DIR}/main/wrf.exe"
check_exe "WRF real.exe (MPI dmpar)" "${WRF_DIR}/main/real.exe"
check_exe "WPS geogrid.exe (MPI)" "${WPS_DIR}/geogrid.exe"
check_exe "WPS metgrid.exe (MPI)" "${WPS_DIR}/metgrid.exe"
check_exe "WPS ungrib.exe (serial)" "${WPS_DIR}/ungrib.exe"

wrfvar=$(find_exe "${WRFDA_DIR}" da_wrfvar.exe)
update_bc=$(find_exe "${WRFDA_DIR}" da_update_bc.exe)
obsproc=$(find_exe "${WRFDA_DIR}" obsproc.exe)
obsgrid=$(find_exe "${OBSGRID_DIR}" obsgrid.exe)
[[ -n "${wrfvar}" ]] && check_exe "WRFDA da_wrfvar.exe (MPI 3D-Var)" "${wrfvar}" || fail "WRFDA da_wrfvar.exe missing"
[[ -n "${update_bc}" ]] && check_exe "WRFDA da_update_bc.exe" "${update_bc}" || fail "WRFDA da_update_bc.exe missing"
[[ -n "${obsproc}" ]] && check_exe "WRFDA obsproc.exe (serial preprocessing)" "${obsproc}" || fail "WRFDA obsproc.exe missing"
[[ -n "${obsgrid}" ]] && check_exe "OBSGRID obsgrid.exe (serial)" "${obsgrid}" || fail "OBSGRID obsgrid.exe missing"

echo "=== RPATH / RUNPATH ==="
mapfile -t stack_libs < <(find "${WRF_STACK_DEPS}/lib" "${WRF_STACK_DEPS}/lib64" -maxdepth 1 -name '*.so*' -type f 2>/dev/null | sort)
check_rpaths "shared libraries in ${WRF_STACK_DEPS}" "${stack_libs[@]}"
mapfile -t stack_exes < <(for e in "${WRF_DIR}/main/wrf.exe" "${WRF_DIR}/main/real.exe" "${WPS_DIR}/geogrid.exe" "${WPS_DIR}/metgrid.exe" "${WPS_DIR}/ungrib.exe" "${wrfvar}" "${update_bc}" "${obsproc}" "${obsgrid}"; do [[ -n "${e}" && -e "${e}" ]] && readlink -f "${e}"; done)
check_rpaths "required executables" "${stack_exes[@]}"

echo "=== OPTIONAL WRF EXECUTABLES ==="
[[ -x "${WRF_DIR}/main/ndown.exe" ]] && check_exe "WRF ndown.exe" "${WRF_DIR}/main/ndown.exe" || not_verified "WRF ndown.exe absent"
[[ -x "${WRF_DIR}/main/tc.exe" ]] && check_exe "WRF tc.exe" "${WRF_DIR}/main/tc.exe" || not_verified "WRF tc.exe absent"

echo "=== CONFIGURATION EVIDENCE ==="
grep -E '^(DM_FC|DM_CC|SFC|SCC)' "${PREFIX}/logs/configure.wrf" || true
grep -E '^(DM_FC|DM_CC|SFC|SCC|COMPRESSION_LIBS|COMPRESSION_INC)' "${PREFIX}/logs/configure.wps" || true
if grep -Ei 'grib2|jasper|png|zlib' "${PREFIX}/logs/wps-compile.log" | tail -n 20; then pass "WPS GRIB2 build evidence recorded"; else fail "No WPS GRIB2 build evidence found"; fi

echo "=== FUNCTIONAL CASES ==="
for case_name in wps_grib2 wrf_em_real wrfda_3dvar obsgrid_little_r; do
    marker="${PREFIX}/tests/results/${case_name}.passed"
    if [[ -f "${marker}" ]]; then pass "${case_name}: $(<"${marker}")"; else not_verified "${case_name}: completed run marker absent"; fi
done

run_smoke() {
    local src=$1 work f
    if [[ ! -d "${src}" ]]; then fail "smoke: case directory not found: ${src}"; return; fi
    if [[ ! -f "${src}/namelist.input" ]]; then not_verified "smoke: namelist.input missing in ${src}"; return; fi
    if ! compgen -G "${src}/met_em.d01.*" >/dev/null; then not_verified "smoke: no met_em.d01.* input in ${src}"; return; fi
    work=$(mktemp -d "${VERIFY_DIR}/smoke.XXXXXX")
    cp -a "${src}/." "${work}/"
    rm -f "${work}"/rsl.out.* "${work}"/rsl.error.*
    for f in "${WRF_DIR}"/run/*; do [[ -e "${work}/$(basename "${f}")" ]] || ln -s "${f}" "${work}/"; done
    echo "smoke work directory: ${work}"
    if ( cd "${work}" && mpirun -np 2 "${WRF_DIR}/main/real.exe" > real.stdout 2>&1 ) && grep -q 'SUCCESS COMPLETE' "${work}/rsl.out.0000"; then
        pass "smoke: mpirun -np 2 real.exe SUCCESS COMPLETE"
    else
        fail "smoke: real.exe did not report SUCCESS COMPLETE (see ${work}/rsl.out.0000, real.stdout)"; return
    fi
    rm -f "${work}"/rsl.out.* "${work}"/rsl.error.*
    if ( cd "${work}" && mpirun -np 2 "${WRF_DIR}/main/wrf.exe" > wrf.stdout 2>&1 ) && grep -q 'SUCCESS COMPLETE' "${work}/rsl.out.0000"; then
        pass "smoke: mpirun -np 2 wrf.exe SUCCESS COMPLETE"
    else
        fail "smoke: wrf.exe did not report SUCCESS COMPLETE (see ${work}/rsl.out.0000, wrf.stdout)"
    fi
}
if [[ -n "${SMOKE_DIR}" ]]; then
    echo "=== SMOKE RUN ==="
    run_smoke "${SMOKE_DIR}"
fi

if command -v sbatch >/dev/null 2>&1; then
    not_verified "Slurm detected; functional tests must run through an allocation"
else
    echo "No Slurm detected. Use: ${WRF_STACK_DEPS}/bin/mpirun -np 2 <program>"
fi

echo "=== PREFIX SIZE ==="
du -sh "${PREFIX}"
find "${PREFIX}" -maxdepth 2 -mindepth 1 -type d -printf '%p\n' | sort

echo "=== SUMMARY ==="
echo "report=${REPORT}"
echo "PASSED=${passes} WARNINGS=${warnings}"
echo "NOT_VERIFIED=${not_verified_count} (not counted as failures)"
if (( failures > 0 )); then
    echo "FAILURES=${failures}"
    exit 1
fi
echo "FAILURES=0"
