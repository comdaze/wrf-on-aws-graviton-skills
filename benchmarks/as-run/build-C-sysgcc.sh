#!/bin/bash
# C: whole stack (Open MPI, HDF5, NetCDF, PnetCDF, WRF dmpar) with the OS compiler GCC 11.5,
# WRF default flags (-O2 -ftree-vectorize -funroll-loops). Comparison only: the compiler
# lives on each node's local disk, so this build is not deliverable as shared storage.
set -Eeuo pipefail
P=/fsx/wrf-cases/builds/sysgcc11
S=/fsx/wrf-cases/builds/skill-scripts
mkdir -p $P/toolchains/gcc-11.5.0/bin $S
tar -xzf /fsx/wrf-cases/bench/skill-scripts.tgz -C $S 2>/dev/null
# test-only: accept a compiler runtime outside PREFIX (the OS libgfortran)
sed -i 's#\[\[ "${resolved}" == "${ARM_GNU_ROOT}"/\* \]\] || die "copied compiler runtime resolves outside PREFIX: ${resolved}"#echo "TEST BUILD: runtime ${resolved}"#' $S/build.sh
grep -q 'TEST BUILD: runtime' $S/build.sh
for t in gcc g++ gfortran cpp gcc-ar gcc-nm gcc-ranlib; do ln -sfn /usr/bin/$t $P/toolchains/gcc-11.5.0/bin/$t; done
cd $S
env PREFIX=$P ARM_GNU_VERSION=11.5.0 SRC_CACHE=/fsx/wrf-stack/src-cache-e2e UPSTREAM_FETCH=0 \
    WORKSPACE=/home/ec2-user/wrf-build-sysgcc11 JOBS=24 ./build.sh wrf
test -x $P/WRF/main/wrf.exe
echo "C build done"
