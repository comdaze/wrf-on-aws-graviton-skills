#!/bin/bash
# Hurricane Matthew 27 km, 48 h: WPS + real.exe + wrf.exe on one node of the queue.
#   sbatch -p <queue> --ntasks-per-node=<cores per node> matthew.sbatch
#SBATCH -J wrf-matthew
#SBATCH -N 1
#SBATCH --exclusive
#SBATCH -o wrf-matthew-%j.out
set -euo pipefail
: "${WRF_RUN_SCRIPTS:?export WRF_RUN_SCRIPTS (directory of run-case.sh on /fsx)}"
exec "${WRF_RUN_SCRIPTS}/run-case.sh" matthew "${WORKDIR:-/fsx/wrf-runs/$(id -un)/matthew-${SLURM_JOB_ID}}"
