#!/bin/bash
# Copyright (C) 2022 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.
# SPDX-License-Identifier: MIT

PREFIX=XXPREFIXXX
# compiler & MPI selection
# The stack has one compiler and one MPI: Arm Compiler for Linux (armgcc) and Open MPI.
# usage: env.sh <compiler> <MPI>
#   compiler: 0 (the vendor compiler, armgcc on aarch64) or 6 (armgcc)
#   MPI:      0 (openmpi)
# env.sh 0 0   ## armgcc with openmpi (also the default without arguments)

case ${1:-0} in 
    0|6)
	export HPC_COMPILER=armgcc
	;;
    *)
	echo "unknown compiler: ${1} (use 0 or 6: armgcc)"
	return 1
	;;
esac

case ${2:-0} in 
    0)
	export HPC_MPI=openmpi
	;;
    *)
	echo "unknown MPI: ${2} (use 0: openmpi)"
	return 1
	;;
esac

source ${PREFIX}/scripts/compiler.sh

export PATH=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/${HPC_TARGET}/bin:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/bin:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/bin:${PATH}
export MANPATH=:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/share/man:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/share/man${MANPATH}
export LD_LIBRARY_PATH=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib64:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/lib64:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/lib:${LD_LIBRARY_PATH}
export PKG_CONFIG_PATH=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib64/pkgconfig:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib/pkgconfig:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/lib64/pkgconfig:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/lib/pkgconfig:${PKG_CONFIG_PATH}

# To support EFA, use libfabric provided by Amazon
if [ -d /opt/amazon/efa ]
then
    export LD_LIBRARY_PATH=/opt/amazon/efa/lib64:${LD_LIBRARY_PATH}
fi
# Keep only absolute entries: an empty entry (from appending to an unset variable) or a relative
# one makes the loader search the current directory, which is often a shared job directory.
export LD_LIBRARY_PATH=$(printf '%s' "${LD_LIBRARY_PATH}" | tr ':' '\n' | grep '^/' | paste -sd: -)
export OMP_STACKSIZE=512M
#export KMP_STACKSIZE=512M
