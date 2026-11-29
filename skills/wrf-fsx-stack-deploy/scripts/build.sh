#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/versions.lock"

WORKSPACE=${WORKSPACE:-${HOME}/wrf-stack-build-${WRF_VERSION}}
PREFIX=${PREFIX:-/fsx/wrf-stack/${WRF_VERSION}}
# All source archives (WRF/WPS/OBSGRID/Noah-MP/Open MPI/dependencies, compiler package)
# are read from SRC_CACHE. Missing files are fetched into it, see fetch_to_cache.
SRC_CACHE=${SRC_CACHE:-/fsx/wrf-stack/src-cache}
CACHE_DIR=${CACHE_DIR:-${SRC_CACHE}}
S3_SRC_URI=${S3_SRC_URI:-}        # e.g. s3://${S3_BUCKET}/wrf-stack/src (uses aws s3 cp, credentials from the environment)
SRC_URL_BASE=${SRC_URL_BASE:-}    # optional HTTPS base URL holding the same file names
UPSTREAM_FETCH=${UPSTREAM_FETCH:-1}            # 1: last resort, download from the upstream URL in versions.lock
MIN_DOWNLOAD_BPS=${MIN_DOWNLOAD_BPS:-51200}    # curl gives up when a transfer stays below this for 60 s
SRC_DIR=${SRC_DIR:-${WORKSPACE}/src}
BUILD_DIR=${BUILD_DIR:-${WORKSPACE}/build}
LOG_DIR=${LOG_DIR:-${PREFIX}/logs}
STATE_DIR=${STATE_DIR:-${PREFIX}/.state}
# Arm Compiler for Linux is installed with its own installer (see README) into
# ARM_COMPILER_PREFIX; its bundled Arm GNU is then copied into ${PREFIX}/toolchains.
ARM_COMPILER_PREFIX=${ARM_COMPILER_PREFIX:-/fsx/aarch64/opt}
ARM_GNU_SOURCE_ROOT=${ARM_GNU_SOURCE_ROOT:-${ARM_COMPILER_PREFIX}/gcc-${ARM_GNU_VERSION}_AmazonLinux-2023}
ARM_GNU_ROOT=${ARM_GNU_ROOT:-${PREFIX}/toolchains/gcc-${ARM_GNU_VERSION}}
ARM_ARCHIVE_NAME=arm-compiler-for-linux_${ARM_COMPILER_VERSION}_AmazonLinux-2023_aarch64.tar
ARM_ARCHIVE=${ARM_ARCHIVE:-}             # 1. local path to the compiler package
ARM_ARCHIVE_URL=${ARM_ARCHIVE_URL:-}     # 4. (pre-signed) URL, downloaded with curl
                                         # 5. ARM_COMPILER_URL from versions.lock when UPSTREAM_FETCH=1
DEPS=${PREFIX}/deps
FORCE=${FORCE:-0}
TARGET=${1:-all}

cpu_jobs=$(nproc)
mem_kb=$(awk '/MemAvailable:/{print $2}' /proc/meminfo)
mem_jobs=$((mem_kb / 2097152))
(( mem_jobs < 1 )) && mem_jobs=1
_default_jobs=${cpu_jobs}
(( mem_jobs < _default_jobs )) && _default_jobs=${mem_jobs}
(( _default_jobs > 32 )) && _default_jobs=32
JOBS=${JOBS:-${_default_jobs}}

log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# Build only onto a mounted FSx for Lustre file system. Never create PREFIX on a
# local disk: if /fsx is not a Lustre mount, mkdir -p would silently succeed on EBS.
findmnt -t lustre /fsx >/dev/null 2>&1 || die "/fsx is not mounted as Lustre (findmnt -t lustre /fsx failed). Mount FSx for Lustre first: sudo mount -t lustre -o noatime,flock \${FSX_DNS}@tcp:/\${FSX_MOUNTNAME} /fsx"
case "${PREFIX}" in
    /fsx/*) ;;
    *) die "PREFIX must be under the Lustre mount /fsx, got: ${PREFIX}" ;;
esac
# Reject any compiler override that points at the system toolchain.
for _v in ARM_GNU_ROOT ARM_GNU_SOURCE_ROOT; do
    case "${!_v}" in
        /usr/*|/bin/*|/opt/amazon/*) die "${_v}=${!_v} is a system path; only the Arm Compiler for Linux GNU toolchain is allowed" ;;
    esac
done

mkdir -p "${WORKSPACE}" "${CACHE_DIR}" "${SRC_DIR}" "${BUILD_DIR}" "${LOG_DIR}" "${STATE_DIR}" "${PREFIX}" "${DEPS}"

safe_remove() {
    local target=$1
    case "${target}" in
        "${WORKSPACE}"/*|"${PREFIX}"/*) rm -rf -- "${target}" ;;
        *) die "refusing to remove path outside workspace/prefix: ${target}" ;;
    esac
}

sha256_file() { sha256sum "$1" | awk '{print $1}'; }

# Place a file at $1 (expected sha256 $2, then any number of candidate URLs). Order:
# already present, S3_SRC_URI via aws s3 cp, then each URL via curl. Downloads are checked
# before they are moved into place; a mismatch aborts. Query strings are never logged
# (pre-signed URLs carry credentials there).
fetch_to_cache() {
    local dest=$1 expected=$2
    shift 2
    local name tmp url
    name=$(basename "${dest}")
    [[ -s "${dest}" ]] && return 0
    mkdir -p "$(dirname "${dest}")"
    tmp="${dest}.part.$$"
    if [[ -n "${S3_SRC_URI}" ]]; then
        command -v aws >/dev/null 2>&1 || die "S3_SRC_URI is set but the aws CLI is not installed"
        log "fetching ${name} from ${S3_SRC_URI%/}/"
        if aws s3 cp --only-show-errors "${S3_SRC_URI%/}/${name}" "${tmp}"; then
            :
        else
            rm -f "${tmp}"; log "WARN: S3 download of ${name} failed"
        fi
    fi
    for url in "$@"; do
        [[ -s "${tmp}" ]] && break
        [[ -n "${url}" ]] || continue
        log "fetching ${name} with curl from ${url%%\?*}"
        curl -fsSL --retry 3 --speed-limit "${MIN_DOWNLOAD_BPS}" --speed-time 60 -o "${tmp}" "${url}" ||
            { rm -f "${tmp}"; log "WARN: curl download of ${name} failed or was slower than ${MIN_DOWNLOAD_BPS} B/s"; }
    done
    [[ -s "${tmp}" ]] || return 1
    local actual
    actual=$(sha256_file "${tmp}")
    if [[ "${actual}" != "${expected}" ]]; then
        rm -f "${tmp}"
        die "checksum mismatch for downloaded ${name}: got ${actual}, expected ${expected}"
    fi
    mv "${tmp}" "${dest}"
}

# Sets ARM_ARCHIVE_PATH. Order: ARM_ARCHIVE, SRC_CACHE/<name>, S3_SRC_URI, ARM_ARCHIVE_URL,
# then ARM_COMPILER_URL (official Arm site) when UPSTREAM_FETCH=1.
locate_arm_archive() {
    [[ -n "${ARM_COMPILER_ARCHIVE_SHA256:-}" ]] || die "set ARM_COMPILER_ARCHIVE_SHA256 for Arm Compiler for Linux ${ARM_COMPILER_VERSION}"
    if [[ -n "${ARM_ARCHIVE}" ]]; then
        [[ -f "${ARM_ARCHIVE}" ]] || die "ARM_ARCHIVE does not exist: ${ARM_ARCHIVE}"
        ARM_ARCHIVE_PATH=${ARM_ARCHIVE}
    else
        ARM_ARCHIVE_PATH=${SRC_CACHE}/${ARM_ARCHIVE_NAME}
        local upstream=
        [[ "${UPSTREAM_FETCH}" == 1 ]] && upstream=${ARM_COMPILER_URL:-}
        fetch_to_cache "${ARM_ARCHIVE_PATH}" "${ARM_COMPILER_ARCHIVE_SHA256}" "${ARM_ARCHIVE_URL}" "${upstream}" ||
            die "Arm compiler package not found: set ARM_ARCHIVE, put ${ARM_ARCHIVE_NAME} in ${SRC_CACHE}, or set S3_SRC_URI / ARM_ARCHIVE_URL (fetch-sources.sh --with-compiler prepares the S3 cache)"
    fi
    [[ "$(sha256_file "${ARM_ARCHIVE_PATH}")" == "${ARM_COMPILER_ARCHIVE_SHA256}" ]] || die "Arm compiler archive checksum mismatch: ${ARM_ARCHIVE_PATH}"
}

# Prints the upstream URL that versions.lock records for a cache file name.
upstream_url_for() {
    local name=$1 entry
    for entry in "${SOURCE_ARCHIVES[@]}"; do
        if [[ "${entry%%|*}" == "${name}" ]]; then
            printf '%s\n' "${entry##*|}"
            return 0
        fi
    done
    return 1
}

verify_archive() {
    local file=$1 expected=$2
    if [[ ! -f "${file}" ]]; then
        local name base_url= upstream=
        name=$(basename "${file}")
        [[ -n "${SRC_URL_BASE}" ]] && base_url="${SRC_URL_BASE%/}/${name}"
        [[ "${UPSTREAM_FETCH}" == 1 ]] && upstream=$(upstream_url_for "${name}" || true)
        fetch_to_cache "${file}" "${expected}" "${base_url}" "${upstream}" ||
            die "missing source archive: ${name} (not in SRC_CACHE=${SRC_CACHE}; run fetch-sources.sh --upload where downloads are fast, then set S3_SRC_URI)"
    fi
    local actual
    actual=$(sha256_file "${file}")
    [[ "${actual}" == "${expected}" ]] || die "checksum mismatch for ${file}: ${actual}"
    gzip -t "${file}"
}

extract_to() {
    local archive=$1 destination=$2 label=$3
    local tmp="${BUILD_DIR}/extract-${label}-$$"
    safe_remove "${tmp}"
    mkdir -p "${tmp}"
    tar -xzf "${archive}" -C "${tmp}"
    local roots=("${tmp}"/*)
    [[ ${#roots[@]} -eq 1 && -d "${roots[0]}" ]] || die "unexpected archive layout: ${archive}"
    safe_remove "${destination}"
    mv "${roots[0]}" "${destination}"
    rmdir "${tmp}"
}

stamp_ok() {
    local name=$1 value=$2
    [[ -f "${STATE_DIR}/${name}.ok" ]] && [[ "$(<"${STATE_DIR}/${name}.ok")" == "${value}" ]]
}
write_stamp() { printf '%s\n' "$2" > "${STATE_DIR}/$1.ok"; }

# Install Arm Compiler for Linux from the located package into ARM_COMPILER_PREFIX.
# Runs the vendor installer as the current user (no sudo); the directory must be writable.
install_arm_compiler() {
    locate_arm_archive
    local stem="arm-compiler-for-linux_${ARM_COMPILER_VERSION}_AmazonLinux-2023"
    local tmp="${BUILD_DIR}/arm-compiler-$$"
    mkdir -p "${ARM_COMPILER_PREFIX}"
    [[ -w "${ARM_COMPILER_PREFIX}" ]] || die "${ARM_COMPILER_PREFIX} is not writable; install the compiler as root first or set ARM_COMPILER_PREFIX"
    safe_remove "${tmp}"; mkdir -p "${tmp}"
    log "Installing Arm Compiler for Linux ${ARM_COMPILER_VERSION} into ${ARM_COMPILER_PREFIX}"
    tar -xf "${ARM_ARCHIVE_PATH}" -C "${tmp}"
    (cd "${tmp}/${stem}" && bash "./${stem}.sh" -a -i "${ARM_COMPILER_PREFIX}" -f)
    safe_remove "${tmp}"
}

prepare_toolchain() {
    if [[ "${FORCE}" == 1 || ! -x "${ARM_GNU_ROOT}/bin/gfortran" ]]; then
        if [[ ! -x "${ARM_GNU_SOURCE_ROOT}/bin/gcc" || ! -x "${ARM_GNU_SOURCE_ROOT}/bin/gfortran" ]]; then
            install_arm_compiler
        fi
        [[ -x "${ARM_GNU_SOURCE_ROOT}/bin/gcc" && -x "${ARM_GNU_SOURCE_ROOT}/bin/gfortran" ]] || die "source Arm GNU toolchain is missing: ${ARM_GNU_SOURCE_ROOT}"
        log "Copying Arm GNU ${ARM_GNU_VERSION} into final prefix"
        safe_remove "${ARM_GNU_ROOT}"
        mkdir -p "$(dirname "${ARM_GNU_ROOT}")"
        cp -a --no-preserve=ownership "${ARM_GNU_SOURCE_ROOT}" "${ARM_GNU_ROOT}"
    fi
    # The copied toolchain's libtool archives (libgfortran.la, libstdc++.la, ...) still record
    # libdir under the staging install. libtool turns that into an RPATH in every library it
    # links (Open MPI Fortran bindings, NetCDF, PnetCDF), so rewrite it to the final location.
    local stale
    stale=$(grep -rIl -F "${ARM_GNU_SOURCE_ROOT}" "${ARM_GNU_ROOT}" 2>/dev/null || true)
    if [[ -n "${stale}" ]]; then
        log "Rewriting $(wc -l <<< "${stale}") toolchain text files from ${ARM_GNU_SOURCE_ROOT} to ${ARM_GNU_ROOT}"
        xargs -d '\n' sed -i "s|${ARM_GNU_SOURCE_ROOT}|${ARM_GNU_ROOT}|g" <<< "${stale}"
    fi
    if grep -rIl -F "${ARM_GNU_SOURCE_ROOT}" "${ARM_GNU_ROOT}" >/dev/null 2>&1; then
        die "copied toolchain still references ${ARM_GNU_SOURCE_ROOT}"
    fi
    "${ARM_GNU_ROOT}/bin/gcc" --version | head -n1 | grep -F "${ARM_GNU_VERSION}" >/dev/null
    "${ARM_GNU_ROOT}/bin/gfortran" --version | head -n1 | grep -F "${ARM_GNU_VERSION}" >/dev/null
    local resolved
    resolved=$("${ARM_GNU_ROOT}/bin/gfortran" -print-file-name=libgfortran.so)
    [[ "${resolved}" == "${ARM_GNU_ROOT}"/* ]] || die "copied compiler runtime resolves outside PREFIX: ${resolved}"
}

configure_environment() {
    arm_runtime=$("${ARM_GNU_ROOT}/bin/gfortran" -print-file-name=libgfortran.so)
    arm_lib=$(dirname "${arm_runtime}")
    export ARM_RUNTIME_LIB="${arm_lib}"
    export STACK_RPATH="${DEPS}/lib:${DEPS}/lib64:${arm_lib}"
    # Drop the system OpenMPI and any Arm/other compiler directories inherited from the caller.
    local _clean_path
    _clean_path=$(tr ':' '\n' <<< "${PATH}" | grep -vE '^/opt/amazon/openmpi|^/opt/arm' | paste -sd: -)
    export PATH="${DEPS}/bin:${ARM_GNU_ROOT}/bin:${_clean_path}"
    export LD_LIBRARY_PATH="${DEPS}/lib:${DEPS}/lib64:${arm_lib}"
    export LIBRARY_PATH="${DEPS}/lib:${DEPS}/lib64:${arm_lib}"
    export CPATH="${DEPS}/include"
    export PKG_CONFIG_PATH="${DEPS}/lib/pkgconfig:${DEPS}/lib64/pkgconfig"
    export CC="${ARM_GNU_ROOT}/bin/gcc"
    export CXX="${ARM_GNU_ROOT}/bin/g++"
    export FC="${ARM_GNU_ROOT}/bin/gfortran"
    export F77="${ARM_GNU_ROOT}/bin/gfortran"
    export F90="${ARM_GNU_ROOT}/bin/gfortran"
    export NETCDF="${DEPS}"
    export NETCDFF="${DEPS}"
    export HDF5="${DEPS}"
    export PNETCDF="${DEPS}"
    export JASPERLIB="${DEPS}/lib"
    export JASPERINC="${DEPS}/include"
    export WRFIO_NCD_LARGE_FILE_SUPPORT=1
    export NETCDF_classic=1
    export OMP_NUM_THREADS=1
    export OMP_STACKSIZE=512M
}

# Fetch and check every archive listed in versions.lock before any compile step, so a
# missing or corrupt package fails in minutes instead of hours into the build.
fetch_sources() {
    local entry name sha
    for entry in "${SOURCE_ARCHIVES[@]}"; do
        name=${entry%%|*}
        sha=${entry#*|}; sha=${sha%%|*}
        verify_archive "${CACHE_DIR}/${name}" "${sha}"
        log "source ok: ${name}"
    done
    if [[ -x "${ARM_GNU_ROOT}/bin/gfortran" || -x "${ARM_GNU_SOURCE_ROOT}/bin/gfortran" ]]; then
        log "Arm GNU toolchain already installed; compiler package not needed"
    else
        locate_arm_archive
        log "source ok: ${ARM_ARCHIVE_NAME}"
    fi
}

validate_arm_compiler() {
    [[ -x "${CC}" && -x "${FC}" ]] || die "Arm GNU compiler is not installed at ${ARM_GNU_ROOT}"
    "${CC}" --version | head -n1 | grep -F "${ARM_GNU_VERSION}" >/dev/null
    "${FC}" --version | head -n1 | grep -F "${ARM_GNU_VERSION}" >/dev/null
    if [[ -n "${ARM_ARCHIVE}" && -f "${ARM_ARCHIVE}" ]]; then
        [[ -n "${ARM_COMPILER_ARCHIVE_SHA256:-}" ]] || die "set ARM_COMPILER_ARCHIVE_SHA256 for Arm Compiler for Linux ${ARM_COMPILER_VERSION}"
        [[ "$(sha256_file "${ARM_ARCHIVE}")" == "${ARM_COMPILER_ARCHIVE_SHA256}" ]] || die "Arm compiler archive checksum mismatch"
    fi
    # No fallback to system gcc or /opt/amazon/openmpi: every tool must resolve under the stack.
    [[ "$(command -v gcc)" == "${ARM_GNU_ROOT}/bin/gcc" ]] || die "gcc on PATH is $(command -v gcc), expected ${ARM_GNU_ROOT}/bin/gcc"
    [[ "$(command -v gfortran)" == "${ARM_GNU_ROOT}/bin/gfortran" ]] || die "gfortran on PATH is not the Arm GNU gfortran"
    [[ "${PATH}${LD_LIBRARY_PATH}${LIBRARY_PATH}" != */opt/amazon/openmpi* ]] || die "/opt/amazon/openmpi is on PATH or library path"
}

build_openmpi() (
    local stamp="${OPENMPI_VERSION}|${ARM_GNU_VERSION}|without-libfabric"
    if [[ "${FORCE}" != 1 ]] && stamp_ok openmpi "${stamp}" && [[ -x "${DEPS}/bin/mpicc" ]] && "${DEPS}/bin/mpirun" --version | head -n1 | grep -F "${OPENMPI_VERSION}" >/dev/null; then
        log "Open MPI ${OPENMPI_VERSION} already verified"
        return
    fi
    exec > >(tee "${LOG_DIR}/openmpi-${OPENMPI_VERSION}.log") 2>&1
    log "Building Open MPI ${OPENMPI_VERSION} with Arm GNU ${ARM_GNU_VERSION}"
    local archive="${CACHE_DIR}/openmpi-${OPENMPI_VERSION}.tar.gz"
    verify_archive "${archive}" "${OPENMPI_ARCHIVE_SHA256}"
    local src="${SRC_DIR}/openmpi-${OPENMPI_VERSION}"
    extract_to "${archive}" "${src}" openmpi
    local bld="${BUILD_DIR}/openmpi-${OPENMPI_VERSION}"
    safe_remove "${bld}"; mkdir -p "${bld}"; cd "${bld}"
    LDFLAGS="-Wl,-rpath,${DEPS}/lib -Wl,-rpath,${DEPS}/lib64 -Wl,-rpath,${ARM_RUNTIME_LIB}" \
    "${src}/configure" \
        --prefix="${DEPS}" \
        --enable-mpi-fortran=all \
        --enable-shared \
        --disable-static \
        --with-libevent=internal \
        --with-hwloc=internal \
        --with-pmix=internal \
        --without-libfabric \
        --without-ucx \
        --without-verbs \
        CC="${CC}" CXX="${CXX}" FC="${FC}" F77="${F77}"
    make -j "${JOBS}"
    make install
    "${DEPS}/bin/mpicc" --showme:command | grep -F "${ARM_GNU_ROOT}" >/dev/null
    "${DEPS}/bin/mpifort" --showme:command | grep -F "${ARM_GNU_ROOT}" >/dev/null
    "${DEPS}/bin/mpirun" --version | head -n1 | grep -F "${OPENMPI_VERSION}" >/dev/null
    write_stamp openmpi "${stamp}"
)

build_zlib() (
    local stamp="${ZLIB_NG_VERSION}|${ARM_GNU_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok zlib "${stamp}" && [[ -f "${DEPS}/lib/libz.so" ]]; then log "zlib-ng already verified"; return; fi
    exec > >(tee "${LOG_DIR}/zlib-ng-${ZLIB_NG_VERSION}.log") 2>&1
    local archive="${CACHE_DIR}/zlib-ng-${ZLIB_NG_VERSION}.tar.gz"
    verify_archive "${archive}" "${ZLIB_NG_ARCHIVE_SHA256}"
    local src="${SRC_DIR}/zlib-ng-${ZLIB_NG_VERSION}"
    extract_to "${archive}" "${src}" zlib
    local bld="${BUILD_DIR}/zlib-ng-${ZLIB_NG_VERSION}"
    safe_remove "${bld}"; mkdir -p "${bld}"; cd "${bld}"
    CC="${CC}" CFLAGS="-O2 -fPIC" LDFLAGS="-Wl,-rpath,${DEPS}/lib -Wl,-rpath,${ARM_RUNTIME_LIB}" \
        "${src}/configure" --prefix="${DEPS}" --zlib-compat
    make -j "${JOBS}"
    make install
    [[ -f "${DEPS}/lib/libz.so" ]]
    write_stamp zlib "${stamp}"
)

build_libpng() (
    local stamp="${LIBPNG_VERSION}|wps-${WPS_ARCHIVE_SHA256}|${ARM_GNU_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok libpng "${stamp}" && [[ -f "${DEPS}/lib/libpng.so" || -f "${DEPS}/lib/libpng16.so" ]]; then log "libpng already verified"; return; fi
    exec > >(tee "${LOG_DIR}/libpng-${LIBPNG_VERSION}.log") 2>&1
    local wps_archive="${CACHE_DIR}/WPS-v${WPS_VERSION}.tar.gz"
    verify_archive "${wps_archive}" "${WPS_ARCHIVE_SHA256}"
    local unpack="${BUILD_DIR}/libpng-source-$$"
    safe_remove "${unpack}"; mkdir -p "${unpack}"
    tar -xzf "${wps_archive}" -C "${unpack}"
    local wps_roots=("${unpack}"/*)
    local bundled="${wps_roots[0]}/external/libpng-${LIBPNG_VERSION}"
    [[ -d "${bundled}" ]] || die "WPS bundled libpng ${LIBPNG_VERSION} is missing"
    local src="${SRC_DIR}/libpng-${LIBPNG_VERSION}"
    safe_remove "${src}"; mv "${bundled}" "${src}"; safe_remove "${unpack}"
    local bld="${BUILD_DIR}/libpng-${LIBPNG_VERSION}"
    safe_remove "${bld}"; mkdir -p "${bld}"; cd "${bld}"
    CPPFLAGS="-I${DEPS}/include" LDFLAGS="-L${DEPS}/lib -Wl,-rpath,${DEPS}/lib -Wl,-rpath,${ARM_RUNTIME_LIB}" \
        "${src}/configure" --prefix="${DEPS}" CC="${CC}"
    make -j "${JOBS}"
    make install
    [[ -f "${DEPS}/lib/libpng16.so" || -f "${DEPS}/lib/libpng.so" ]]
    write_stamp libpng "${stamp}"
)

build_jasper() (
    local stamp="${JASPER_VERSION}|${ZLIB_NG_VERSION}|${ARM_GNU_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok jasper "${stamp}" && [[ -f "${DEPS}/lib/libjasper.so" ]]; then log "JasPer already verified"; return; fi
    exec > >(tee "${LOG_DIR}/jasper-${JASPER_VERSION}.log") 2>&1
    local archive="${CACHE_DIR}/jasper-${JASPER_VERSION}.tar.gz"
    verify_archive "${archive}" "${JASPER_ARCHIVE_SHA256}"
    local src="${SRC_DIR}/jasper-${JASPER_VERSION}"
    extract_to "${archive}" "${src}" jasper
    local bld="${BUILD_DIR}/jasper-${JASPER_VERSION}"
    safe_remove "${bld}"; mkdir -p "${bld}"
    cmake -S "${src}" -B "${bld}" \
        -DCMAKE_INSTALL_PREFIX="${DEPS}" \
        -DCMAKE_PREFIX_PATH="${DEPS}" \
        -DCMAKE_C_COMPILER="${CC}" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DCMAKE_INSTALL_RPATH="${DEPS}/lib;${ARM_RUNTIME_LIB}" \
        -DJAS_ENABLE_DOC=OFF \
        -DJAS_ENABLE_LIBJPEG=OFF
    cmake --build "${bld}" -j "${JOBS}"
    cmake --install "${bld}"
    [[ -f "${DEPS}/lib/libjasper.so" ]]
    write_stamp jasper "${stamp}"
)

build_hdf5() (
    local stamp="${HDF5_VERSION}|${ARM_GNU_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok hdf5 "${stamp}" && [[ -x "${DEPS}/bin/h5fc" ]]; then log "HDF5 already verified"; return; fi
    exec > >(tee "${LOG_DIR}/hdf5-${HDF5_VERSION}.log") 2>&1
    local archive="${CACHE_DIR}/hdf5-${HDF5_VERSION}.tar.gz"
    verify_archive "${archive}" "${HDF5_ARCHIVE_SHA256}"
    local src="${SRC_DIR}/hdf5-${HDF5_VERSION}"
    extract_to "${archive}" "${src}" hdf5
    local bld="${BUILD_DIR}/hdf5-${HDF5_VERSION}"
    safe_remove "${bld}"; mkdir -p "${bld}"; cd "${bld}"
    CPPFLAGS="-I${DEPS}/include" LDFLAGS="-L${DEPS}/lib -Wl,-rpath,${DEPS}/lib -Wl,-rpath,${ARM_RUNTIME_LIB}" \
        "${src}/configure" --prefix="${DEPS}" --with-zlib="${DEPS}" --enable-fortran --enable-hl --enable-shared --disable-static --disable-parallel CC="${CC}" FC="${FC}"
    make -j "${JOBS}"
    make install
    "${DEPS}/bin/h5fc" -showconfig | grep -E 'HDF5 Version:.*1\.14\.4' >/dev/null
    write_stamp hdf5 "${stamp}"
)

build_pnetcdf() (
    local stamp="${PNETCDF_VERSION}|${OPENMPI_VERSION}|${ARM_GNU_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok pnetcdf "${stamp}" && [[ -x "${DEPS}/bin/pnetcdf-config" ]]; then log "PnetCDF already verified"; return; fi
    exec > >(tee "${LOG_DIR}/pnetcdf-${PNETCDF_VERSION}.log") 2>&1
    local archive="${CACHE_DIR}/pnetcdf-${PNETCDF_VERSION}.tar.gz"
    verify_archive "${archive}" "${PNETCDF_ARCHIVE_SHA256}"
    local src="${SRC_DIR}/pnetcdf-${PNETCDF_VERSION}"
    extract_to "${archive}" "${src}" pnetcdf
    local bld="${BUILD_DIR}/pnetcdf-${PNETCDF_VERSION}"
    safe_remove "${bld}"; mkdir -p "${bld}"; cd "${bld}"
    LDFLAGS="-Wl,-rpath,${DEPS}/lib -Wl,-rpath,${DEPS}/lib64 -Wl,-rpath,${ARM_RUNTIME_LIB}" \
    "${src}/configure" --prefix="${DEPS}" --enable-shared --disable-static \
        CC="${DEPS}/bin/mpicc" CXX="${DEPS}/bin/mpicxx" FC="${DEPS}/bin/mpifort" F77="${DEPS}/bin/mpifort"
    make -j "${JOBS}"
    make install
    "${DEPS}/bin/pnetcdf-config" --version | grep -F "${PNETCDF_VERSION}" >/dev/null
    write_stamp pnetcdf "${stamp}"
)

build_netcdf_c() (
    local stamp="${NETCDF_C_VERSION}|${HDF5_VERSION}|${ARM_GNU_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok netcdf-c "${stamp}" && [[ "$("${DEPS}/bin/nc-config" --version 2>/dev/null)" == "netCDF ${NETCDF_C_VERSION}" ]]; then log "NetCDF-C already verified"; return; fi
    exec > >(tee "${LOG_DIR}/netcdf-c-${NETCDF_C_VERSION}.log") 2>&1
    local archive="${CACHE_DIR}/netcdf-c-${NETCDF_C_VERSION}.tar.gz"
    verify_archive "${archive}" "${NETCDF_C_ARCHIVE_SHA256}"
    local src="${SRC_DIR}/netcdf-c-${NETCDF_C_VERSION}"
    extract_to "${archive}" "${src}" netcdf-c
    local bld="${BUILD_DIR}/netcdf-c-${NETCDF_C_VERSION}"
    safe_remove "${bld}"; mkdir -p "${bld}"; cd "${bld}"
    CPPFLAGS="-I${DEPS}/include" LDFLAGS="-L${DEPS}/lib -Wl,-rpath,${DEPS}/lib -Wl,-rpath,${DEPS}/lib64 -Wl,-rpath,${ARM_RUNTIME_LIB}" \
        "${src}/configure" --prefix="${DEPS}" --enable-netcdf-4 --enable-shared --disable-static --disable-dap CC="${CC}"
    make -j "${JOBS}"
    make install
    [[ "$("${DEPS}/bin/nc-config" --version)" == "netCDF ${NETCDF_C_VERSION}" ]]
    write_stamp netcdf-c "${stamp}"
)

build_netcdf_fortran() (
    local stamp="${NETCDF_FORTRAN_VERSION}|${NETCDF_C_VERSION}|${ARM_GNU_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok netcdf-fortran "${stamp}" && "${DEPS}/bin/nf-config" --version | grep -F "${NETCDF_FORTRAN_VERSION}" >/dev/null 2>&1; then log "NetCDF-Fortran already verified"; return; fi
    exec > >(tee "${LOG_DIR}/netcdf-fortran-${NETCDF_FORTRAN_VERSION}.log") 2>&1
    local archive="${CACHE_DIR}/netcdf-fortran-${NETCDF_FORTRAN_VERSION}.tar.gz"
    verify_archive "${archive}" "${NETCDF_FORTRAN_ARCHIVE_SHA256}"
    local src="${SRC_DIR}/netcdf-fortran-${NETCDF_FORTRAN_VERSION}"
    extract_to "${archive}" "${src}" netcdf-fortran
    local bld="${BUILD_DIR}/netcdf-fortran-${NETCDF_FORTRAN_VERSION}"
    safe_remove "${bld}"; mkdir -p "${bld}"; cd "${bld}"
    CPPFLAGS="-I${DEPS}/include" LDFLAGS="-L${DEPS}/lib -Wl,-rpath,${DEPS}/lib -Wl,-rpath,${DEPS}/lib64 -Wl,-rpath,${ARM_RUNTIME_LIB}" \
        "${src}/configure" --prefix="${DEPS}" --enable-shared --disable-static CC="${CC}" FC="${FC}" F77="${F77}"
    make -j "${JOBS}"
    make install
    "${DEPS}/bin/nf-config" --version | grep -F "${NETCDF_FORTRAN_VERSION}" >/dev/null
    write_stamp netcdf-fortran "${stamp}"
)

build_deps() {
    build_zlib
    build_libpng
    build_jasper
    build_openmpi
    export PATH="${DEPS}/bin:${ARM_GNU_ROOT}/bin:${PATH}"
    build_hdf5
    build_pnetcdf
    build_netcdf_c
    build_netcdf_fortran
}

install_noahmp() {
    local tree=$1
    local archive="${CACHE_DIR}/noahmp-${NOAHMP_COMMIT}.tar.gz"
    verify_archive "${archive}" "${NOAHMP_ARCHIVE_SHA256}"
    local tmp="${BUILD_DIR}/noahmp-${NOAHMP_COMMIT}-$$"
    safe_remove "${tmp}"; mkdir -p "${tmp}"
    tar -xzf "${archive}" -C "${tmp}"
    local roots=("${tmp}"/*)
    [[ ${#roots[@]} -eq 1 && -d "${roots[0]}" ]]
    safe_remove "${tree}/phys/noahmp"
    mv "${roots[0]}" "${tree}/phys/noahmp"
    rm -f "${tree}/phys/noahmp/.git"
    printf '%s\n' "${NOAHMP_COMMIT}" > "${tree}/phys/noahmp/.wrf-submodule-commit"
    rmdir "${tmp}"
}

menu_choice() {
    local menu=$1 mode=$2 line compact
    if [[ "${mode}" == dmpar ]]; then
        line=$(grep -Ei 'dmpar' "${menu}" | grep -Ei 'GNU|gfortran' | head -n1 || true)
        [[ -n "${line}" ]] || die "could not find dmpar GNU configure option in ${menu}"
        compact=$(grep -oE '[0-9]+\.?[[:space:]]*\(dmpar\)' <<< "${line}" | head -n1 || true)
        if [[ -n "${compact}" ]]; then
            grep -oE '^[0-9]+' <<< "${compact}"
        else
            sed -E 's/^[[:space:]]*([0-9]+).*/\1/' <<< "${line}"
        fi
    else
        line=$(grep -Ei 'serial' "${menu}" | grep -Ei 'GNU|gfortran' | head -n1 || true)
        [[ -n "${line}" ]] || line=$(grep -Ei 'GNU|gfortran' "${menu}" | head -n1 || true)
        [[ -n "${line}" ]] || die "could not find serial GNU configure option in ${menu}"
        sed -E 's/^[[:space:]]*([0-9]+).*/\1/' <<< "${line}"
    fi
}

append_rpath() {
    local file=$1 variable=$2 flags="-Wl,-rpath,${DEPS}/lib -Wl,-rpath,${DEPS}/lib64 -Wl,-rpath,${ARM_RUNTIME_LIB}"
    if grep -Eq "^${variable}[[:space:]]*=" "${file}"; then
        sed -i -E "/^${variable}[[:space:]]*=/ s|$| ${flags}|" "${file}"
    fi
}

wrf_tree_ok() {
    [[ -x "${PREFIX}/WRF/main/wrf.exe" && -x "${PREFIX}/WRF/main/real.exe" ]] &&
    [[ "$(cat "${PREFIX}/WRF/phys/noahmp/.wrf-submodule-commit" 2>/dev/null)" == "${NOAHMP_COMMIT}" ]]
}

build_wrf() (
    local stamp="${WRF_VERSION}|${WRF_COMMIT}|${NOAHMP_COMMIT}|${ARM_GNU_VERSION}|${OPENMPI_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok wrf "${stamp}" && wrf_tree_ok; then log "WRF already verified"; return; fi
    exec > >(tee "${LOG_DIR}/wrf-${WRF_VERSION}.log") 2>&1
    build_deps
    local archive="${CACHE_DIR}/WRF-v${WRF_VERSION}.tar.gz"
    verify_archive "${archive}" "${WRF_ARCHIVE_SHA256}"
    local tree="${PREFIX}/WRF"
    extract_to "${archive}" "${tree}" wrf
    install_noahmp "${tree}"
    cd "${tree}"
    ./clean -a || true
    local menu="${LOG_DIR}/wrf-configure-menu.log"
    printf '1\n1\n' | ./configure > "${menu}" 2>&1
    local choice; choice=$(menu_choice "${menu}" dmpar)
    log "WRF GNU dmpar configure choice: ${choice}"
    printf '%s\n1\n' "${choice}" | ./configure 2>&1 | tee "${LOG_DIR}/wrf-configure.log"
    append_rpath configure.wrf LDFLAGS_LOCAL
    cp configure.wrf "${LOG_DIR}/configure.wrf"
    grep -E '^(DM_FC|DM_CC|SFC|SCC)' configure.wrf | tee "${LOG_DIR}/wrf-compiler-selection.txt"
    ./compile -j "${JOBS}" em_real 2>&1 | tee "${LOG_DIR}/wrf-compile.log"
    [[ -x main/wrf.exe && -x main/real.exe ]]
    write_stamp wrf "${stamp}"
)

wps_tree_ok() { [[ -x "${PREFIX}/WPS/geogrid.exe" && -x "${PREFIX}/WPS/metgrid.exe" && -x "${PREFIX}/WPS/ungrib.exe" ]]; }
build_wps() (
    local stamp="${WPS_VERSION}|${WPS_COMMIT}|wrf-${WRF_VERSION}|jasper-${JASPER_VERSION}|libpng-${LIBPNG_VERSION}|zlib-${ZLIB_NG_VERSION}|${ARM_GNU_VERSION}|${OPENMPI_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok wps "${stamp}" && wps_tree_ok; then log "WPS already verified"; return; fi
    exec > >(tee "${LOG_DIR}/wps-${WPS_VERSION}.log") 2>&1
    build_wrf
    local archive="${CACHE_DIR}/WPS-v${WPS_VERSION}.tar.gz"
    verify_archive "${archive}" "${WPS_ARCHIVE_SHA256}"
    local tree="${PREFIX}/WPS"
    extract_to "${archive}" "${tree}" wps
    cd "${tree}"
    export WRF_DIR="${PREFIX}/WRF"
    export PERL=/usr/bin/perl
    # Upstream WPS 4.6.0 has no aarch64 GNU stanza. Its x86_64 GNU
    # settings are architecture-neutral, so expose that stanza on aarch64.
    sed -i -E '/^#ARCH.*Linux.*x86_64, gfortran/ s/x86_64/x86_64 aarch64/' arch/configure.defaults
    grep -qE '^#ARCH.*Linux.*aarch64.*gfortran' arch/configure.defaults || die "failed to add WPS aarch64 GNU platform"
    local menu="${LOG_DIR}/wps-configure-menu.log"
    printf '1\n' | ./configure > "${menu}" 2>&1
    local choice; choice=$(menu_choice "${menu}" dmpar)
    log "WPS GNU dmpar configure choice: ${choice}"
    printf '%s\n' "${choice}" | ./configure 2>&1 | tee "${LOG_DIR}/wps-configure.log"
    # WPS uses the legacy NetCDF Fortran nf_* API but upstream only adds
    # -lnetcdf. Link NetCDF-Fortran first, then NetCDF-C.
    sed -i -E 's/[[:space:]]-lnetcdf/ -lnetcdff -lnetcdf/g' configure.wps
    append_rpath configure.wps LDFLAGS
    cp configure.wps "${LOG_DIR}/configure.wps"
    grep -E '^(SFC|SCC|DM_FC|DM_CC|WRF_DIR|COMPRESSION_LIBS|COMPRESSION_INC)' configure.wps | tee "${LOG_DIR}/wps-compiler-selection.txt" || true
    ./compile 2>&1 | tee "${LOG_DIR}/wps-compile.log"
    [[ -x geogrid.exe && -x metgrid.exe && -x ungrib.exe ]]
    write_stamp wps "${stamp}"
)

wrfda_tree_ok() {
    [[ -x "${PREFIX}/WRFDA/var/build/da_wrfvar.exe" ]] &&
    find "${PREFIX}/WRFDA" -type f -name da_update_bc.exe -perm -111 | grep -q . &&
    find "${PREFIX}/WRFDA" -type f -name obsproc.exe -perm -111 | grep -q .
}
build_wrfda() (
    local stamp="${WRF_VERSION}|${WRF_COMMIT}|${NOAHMP_COMMIT}|3dvar|${ARM_GNU_VERSION}|${OPENMPI_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok wrfda "${stamp}" && wrfda_tree_ok; then log "WRFDA already verified"; return; fi
    exec > >(tee "${LOG_DIR}/wrfda-${WRF_VERSION}.log") 2>&1
    build_deps
    local archive="${CACHE_DIR}/WRF-v${WRF_VERSION}.tar.gz"
    verify_archive "${archive}" "${WRF_ARCHIVE_SHA256}"
    local tree="${PREFIX}/WRFDA"
    extract_to "${archive}" "${tree}" wrfda
    install_noahmp "${tree}"
    cd "${tree}"
    ./clean -a || true
    local menu="${LOG_DIR}/wrfda-configure-menu.log"
    printf '1\n1\n' | ./configure wrfda > "${menu}" 2>&1
    local choice; choice=$(menu_choice "${menu}" dmpar)
    log "WRFDA GNU dmpar configure choice: ${choice}"
    printf '%s\n1\n' "${choice}" | ./configure wrfda 2>&1 | tee "${LOG_DIR}/wrfda-configure.log"
    append_rpath configure.wrf LDFLAGS_LOCAL
    cp configure.wrf "${LOG_DIR}/configure.wrfda"
    ./compile -j "${JOBS}" all_wrfvar 2>&1 | tee "${LOG_DIR}/wrfda-compile.log"
    wrfda_tree_ok
    write_stamp wrfda "${stamp}"
)

obsgrid_tree_ok() { [[ -x "${PREFIX}/OBSGRID/obsgrid.exe" || -x "${PREFIX}/OBSGRID/src/obsgrid.exe" ]]; }
build_obsgrid() (
    local stamp="${OBSGRID_COMMIT}|serial|netcdf-${NETCDF_C_VERSION}-${NETCDF_FORTRAN_VERSION}|${ARM_GNU_VERSION}"
    if [[ "${FORCE}" != 1 ]] && stamp_ok obsgrid "${stamp}" && obsgrid_tree_ok; then log "OBSGRID already verified"; return; fi
    exec > >(tee "${LOG_DIR}/obsgrid-${OBSGRID_COMMIT}.log") 2>&1
    build_deps
    local archive="${CACHE_DIR}/OBSGRID-${OBSGRID_COMMIT}.tar.gz"
    verify_archive "${archive}" "${OBSGRID_ARCHIVE_SHA256}"
    local tree="${PREFIX}/OBSGRID"
    extract_to "${archive}" "${tree}" obsgrid
    cd "${tree}"
    ./clean -a 2>/dev/null || ./clean 2>/dev/null || true
    # Upstream OBSGRID has no aarch64 stanza. Reuse its GNU Linux settings;
    # the flags are architecture-neutral and the compiler comes from PATH.
    sed -i -E '/^#ARCH.*PC Linux.*x86_64, gfortran compiler/ s/x86_64/x86_64 aarch64/' arch/configure.defaults
    grep -qE '^#ARCH.*Linux.*aarch64.*gfortran' arch/configure.defaults || die "failed to add OBSGRID aarch64 GNU platform"
    local menu="${LOG_DIR}/obsgrid-configure-menu.log"
    printf '1\n' | ./configure > "${menu}" 2>&1
    local choice; choice=$(menu_choice "${menu}" serial)
    log "OBSGRID GNU serial configure choice: ${choice}"
    printf '%s\n' "${choice}" | ./configure 2>&1 | tee "${LOG_DIR}/obsgrid-configure.log"
    if [[ -f configure.oa ]]; then
        sed -i -E "s|^CPP[[:space:]]*=.*|CPP             =       ${ARM_GNU_ROOT}/bin/cpp -P -nostdinc -traditional-cpp|" configure.oa
        sed -i -E "s|^NETCDF_LIBS[[:space:]]*=.*|NETCDF_LIBS     =       -L${DEPS}/lib -lnetcdff -lnetcdf|" configure.oa
        sed -i -E '/^FFLAGS[[:space:]]*=/ s|$| -fallow-argument-mismatch|' configure.oa
        sed -i -E '/^F77FLAGS[[:space:]]*=/ s|$| -fallow-argument-mismatch|' configure.oa
        append_rpath configure.oa LDFLAGS
    fi
    cp configure.oa "${LOG_DIR}/configure.oa" 2>/dev/null || true
    log "OBSGRID upstream Makefile lacks parallel dependency edges; compiling obsgrid target serially"
    MAKEFLAGS= ./compile obsgrid 2>&1 | tee "${LOG_DIR}/obsgrid-compile.log"
    obsgrid_tree_ok
    write_stamp obsgrid "${stamp}"
)

write_manifest() {
    install -m 0644 "${SCRIPT_DIR}/versions.lock" "${PREFIX}/versions.lock"
    install -m 0644 "${SCRIPT_DIR}/README.md" "${PREFIX}/README.md"
    install -m 0755 "${SCRIPT_DIR}/build.sh" "${PREFIX}/build.sh"
    install -m 0755 "${SCRIPT_DIR}/verify.sh" "${PREFIX}/verify.sh"
    install -m 0755 "${SCRIPT_DIR}/env.sh" "${PREFIX}/env.sh"
    install -m 0755 "${SCRIPT_DIR}/node-bootstrap.sh" "${PREFIX}/node-bootstrap.sh"
    {
        echo "built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "host=$(hostname -f)"
        echo "architecture=$(uname -m)"
        echo "jobs=${JOBS}"
        echo "prefix=${PREFIX}"
        echo "workspace=${WORKSPACE}"
        echo "aws_hpc_builder_pinned=${AWS_HPC_BUILDER_COMMIT}"
        echo "skill_repo_commit=$(git -C "${SCRIPT_DIR}" rev-parse HEAD 2>/dev/null || echo unknown)"
        echo "cc=$(${CC} --version | head -n1)"
        echo "fc=$(${FC} --version | head -n1)"
        [[ -x "${DEPS}/bin/mpirun" ]] && echo "mpi=$(${DEPS}/bin/mpirun --version | head -n1)"
        [[ -x "${DEPS}/bin/nc-config" ]] && echo "netcdf_c=$(${DEPS}/bin/nc-config --version)"
        [[ -x "${DEPS}/bin/nf-config" ]] && echo "netcdf_fortran=$(${DEPS}/bin/nf-config --version)"
    } > "${PREFIX}/installed-versions.txt"
}

main() {
    log "workspace=${WORKSPACE} prefix=${PREFIX} jobs=${JOBS} target=${TARGET}"
    if [[ "${TARGET}" == sources ]]; then
        fetch_sources
        log "completed target=sources"
        return
    fi
    prepare_toolchain
    configure_environment
    validate_arm_compiler
    case "${TARGET}" in
        deps) build_deps ;;
        wrf) build_wrf ;;
        wps) build_wps ;;
        wrfda) build_wrfda ;;
        obsgrid) build_obsgrid ;;
        all) fetch_sources; build_deps; build_wrf; build_wps; build_wrfda; build_obsgrid ;;
        *) die "usage: $0 [sources|deps|wrf|wps|wrfda|obsgrid|all]" ;;
    esac
    write_manifest
    log "completed target=${TARGET}"
}

main "$@"
