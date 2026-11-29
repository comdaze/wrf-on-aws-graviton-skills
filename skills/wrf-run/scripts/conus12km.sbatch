#!/bin/bash
# NCAR CONUS 12 km benchmark, 12 h (600 steps). Scale with -N:
#   sbatch -p <queue> -N <nodes> --ntasks-per-node=<cores per node> conus12km.sbatch
#SBATCH -J wrf-conus12km
#SBATCH --exclusive
#SBATCH -o wrf-conus12km-%j.out
set -euo pipefail
: "${WRF_RUN_SCRIPTS:?export WRF_RUN_SCRIPTS (directory of run-case.sh on /fsx)}"
exec "${WRF_RUN_SCRIPTS}/run-case.sh" conus12km "${WORKDIR:-/fsx/wrf-runs/$(id -un)/conus12km-${SLURM_JOB_ID}}"
