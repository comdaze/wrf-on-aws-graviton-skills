#!/usr/bin/env bash
# Runtime environment for the relocatable-at-/fsx WRF stack.
# Cluster nodes must mount the FSx for Lustre filesystem at /fsx.
# PREFIX defaults to /fsx/wrf-stack/${WRF_VERSION}; override by exporting PREFIX
# (the stack must have been built at the same path: RPATHs are absolute).

export WRF_VERSION="${WRF_VERSION:-4.6.0}"
export PREFIX="${PREFIX:-/fsx/wrf-stack/${WRF_VERSION}}"
export ARM_GNU_VERSION="${ARM_GNU_VERSION:-13.2.0}"
export ARM_GNU_ROOT="${PREFIX}/toolchains/gcc-${ARM_GNU_VERSION}"

if ! findmnt -t lustre /fsx >/dev/null 2>&1; then
    echo "ERROR: /fsx is not mounted as Lustre; refusing to load the WRF stack" >&2
    return 1 2>/dev/null || exit 1
fi
export WRF_STACK_DEPS="${PREFIX}/deps"
export WRF_DIR="${PREFIX}/WRF"
export WPS_DIR="${PREFIX}/WPS"
export WRFDA_DIR="${PREFIX}/WRFDA"
export OBSGRID_DIR="${PREFIX}/OBSGRID"

_arm_runtime=$(${ARM_GNU_ROOT}/bin/gfortran -print-file-name=libgfortran.so 2>/dev/null || true)
if [[ -n "${_arm_runtime}" && "${_arm_runtime}" != "libgfortran.so" ]]; then
    _arm_lib=$(dirname "${_arm_runtime}")
else
    _arm_lib="${ARM_GNU_ROOT}/lib64"
fi

# Never pick up the system OpenMPI.
_clean_path=$(tr ':' '\n' <<< "${PATH:-/usr/local/bin:/usr/bin:/bin}" | grep -v '^/opt/amazon/openmpi' | paste -sd: -)
export PATH="${WRF_STACK_DEPS}/bin:${ARM_GNU_ROOT}/bin:${WRF_DIR}/main:${WPS_DIR}:${WRFDA_DIR}/var/build:${WRFDA_DIR}/var/obsproc:${OBSGRID_DIR}:${_clean_path}"
export LD_LIBRARY_PATH="${WRF_STACK_DEPS}/lib:${WRF_STACK_DEPS}/lib64:${_arm_lib}"
export LIBRARY_PATH="${WRF_STACK_DEPS}/lib:${WRF_STACK_DEPS}/lib64:${_arm_lib}"
export CPATH="${WRF_STACK_DEPS}/include"
export PKG_CONFIG_PATH="${WRF_STACK_DEPS}/lib/pkgconfig:${WRF_STACK_DEPS}/lib64/pkgconfig"

export CC="${ARM_GNU_ROOT}/bin/gcc"
export CXX="${ARM_GNU_ROOT}/bin/g++"
export FC="${ARM_GNU_ROOT}/bin/gfortran"
export F77="${ARM_GNU_ROOT}/bin/gfortran"
export F90="${ARM_GNU_ROOT}/bin/gfortran"
export MPICC="${WRF_STACK_DEPS}/bin/mpicc"
export MPICXX="${WRF_STACK_DEPS}/bin/mpicxx"
export MPIFC="${WRF_STACK_DEPS}/bin/mpifort"
export MPIF90="${WRF_STACK_DEPS}/bin/mpif90"

export NETCDF="${WRF_STACK_DEPS}"
export NETCDFF="${WRF_STACK_DEPS}"
export HDF5="${WRF_STACK_DEPS}"
export PNETCDF="${WRF_STACK_DEPS}"
export JASPERLIB="${WRF_STACK_DEPS}/lib"
export JASPERINC="${WRF_STACK_DEPS}/include"
export WRFIO_NCD_LARGE_FILE_SUPPORT=1
export NETCDF_classic=1
export OMP_NUM_THREADS="${OMP_NUM_THREADS:-1}"
export OMP_STACKSIZE="${OMP_STACKSIZE:-512M}"
export KMP_STACKSIZE="${KMP_STACKSIZE:-512M}"
ulimit -s unlimited 2>/dev/null || true

unset _arm_runtime _arm_lib _clean_path
