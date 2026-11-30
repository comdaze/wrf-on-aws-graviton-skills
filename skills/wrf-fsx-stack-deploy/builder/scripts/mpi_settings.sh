#!/bin/bash
# Copyright (C) 2022 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.
# SPDX-License-Identifier: MIT

HPC_MPI_DEBUG=${HPC_MPI_DEBUG:-0}
# Open MPI refuses to run as root unless told otherwise. Keep that guard for every user; root
# jobs opt in explicitly with HPC_MPI_ALLOW_ROOT=1.
hpc_mpi_root_optin()
{
    if [ "$(id -u)" -eq 0 ]
    then
	if [ "${HPC_MPI_ALLOW_ROOT}" == "1" ]
	then
	    export OMPI_ALLOW_RUN_AS_ROOT=1
	    export OMPI_ALLOW_RUN_AS_ROOT_CONFIRM=1
	else
	    echo "mpi_settings.sh: running as root; mpirun refuses that unless HPC_MPI_ALLOW_ROOT=1 (prefer a regular user)" 1>&2
	fi
    fi
}

# Open MPI is the only MPI of the stack.
hpc_enable_rdma()
{
    # more details see: ompi_info
    hpc_mpi_root_optin
    export OMPI_MCA_mtl=ofi
    export OMPI_MCA_pml=cm
    export OMPI_MCA_mtl_ofi_provider_include=${1}
}

hpc_set_mpi()
{
    # more details see: ompi_info
    hpc_mpi_root_optin
    export OMPI_MCA_btl=tcp,vader,self
    export OMPI_MCA_pml=ob1
}

# Report bindings: mpirun --report-bindings
hpc_enable_mpi_debug()
{
    export MPI_SHOW_BIND_OPTS="--report-bindings"
    export OMPI_MCA_pml_base_verbose=10
    export OMPI_MCA_mtl_base_verbose=10
    export OMPI_MCA_btl_base_verbose=10
}

# RDMA Detector
if (fi_info -p efa > /dev/null 2>&1)
then
    hpc_enable_rdma efa
elif (fi_info -p verbs > /dev/null 2>&1)
then
    hpc_enable_rdma verbs
else
    hpc_set_mpi
fi

if [ ${HPC_MPI_DEBUG} -eq 1 ]
then
    hpc_enable_mpi_debug
fi
