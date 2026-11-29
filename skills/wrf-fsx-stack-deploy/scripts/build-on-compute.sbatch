#!/bin/bash
# Build the WRF stack on a compute node of the queue it will run on, so the CPU matches.
# Submit from the head node with the variables below exported, for example:
#   export WRF_SKILL_SCRIPTS=/fsx/src/wrf-fsx-stack-deploy/scripts
#   export HPC_BUILDER_DIR=/fsx/src/aws-hpc-builder HPC_BUILDER_REF=<commit>
#   export HPC_SRC_S3=s3://<bucket>/<prefix> AWS_REGION=<region>     # China regions
#   sbatch --partition=<queue> $WRF_SKILL_SCRIPTS/build-on-compute.sbatch
# Progress: $WRF_SKILL_SCRIPTS/build-wrf-stack.sh status (log in /fsx/log/wrf-stack-build.log)
#SBATCH --job-name=wrf-stack-build
#SBATCH --nodes=1
#SBATCH --exclusive
#SBATCH --time=04:00:00
#SBATCH --output=wrf-stack-build-%j.out
set -euo pipefail
: "${WRF_SKILL_SCRIPTS:?export WRF_SKILL_SCRIPTS (directory of build-wrf-stack.sh on /fsx)}"
: "${HPC_BUILDER_DIR:?export HPC_BUILDER_DIR (aws-hpc-builder fork checkout on /fsx)}"
export PREFIX=${PREFIX:-/fsx}
export HPC_CPU_TARGET=${HPC_CPU_TARGET:-neoverse-v2}
export HPC_OPT_PROFILE=${HPC_OPT_PROFILE:-ieee}
exec "${WRF_SKILL_SCRIPTS}/build-wrf-stack.sh" run
