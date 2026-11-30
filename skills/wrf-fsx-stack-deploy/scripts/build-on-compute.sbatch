#!/bin/bash
# Build the WRF stack on a compute node of the queue it will run on, so the CPU matches.
# Submit from the head node with the variables below exported, for example:
#   export WRF_SKILL_SCRIPTS=/fsx/src/wrf-skills/wrf-fsx-stack-deploy/scripts   # the skill on FSx (not under PREFIX), with builder/
#   export HPC_BUILDER_SHA256=<builder-sha256 printed by package-skills.sh>       # unless the skill is a git clone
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
export PREFIX=${PREFIX:-/fsx}
export HPC_CPU_TARGET=${HPC_CPU_TARGET:-neoverse-v2}
export HPC_OPT_PROFILE=${HPC_OPT_PROFILE:-ieee}
exec "${WRF_SKILL_SCRIPTS}/build-wrf-stack.sh" run
