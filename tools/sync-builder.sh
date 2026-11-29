#!/usr/bin/env bash
# Refresh skills/wrf-fsx-stack-deploy/builder/ from an aws-hpc-builder checkout: only the files
# the WRF stack uses on Graviton with Arm GNU (or GNU) and Open MPI are copied, byte for byte;
# modules/modules.dep keeps only the armgcc-openmpi and gcc-openmpi lines of those modules.
#
#   tools/sync-builder.sh <aws-hpc-builder checkout> [<git ref>, default HEAD]
#
# Review the diff, rebuild and verify the stack (see the skill) before committing the result.
set -euo pipefail

SRC_REPO=${1:?usage: $0 <aws-hpc-builder checkout> [<git ref>]}
REF=${2:-HEAD}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DST=${HERE}/skills/wrf-fsx-stack-deploy/builder

MODS=(compiler openmpi zlib hdf5 pnetcdf netcdf-c netcdf-fortran jasper wrf wps wrfda obsgrid)
FILES=(LICENSE hpc_build.sh modules/sources.lock
       scripts/compiler.sh scripts/env_template.sh scripts/mpi_settings.sh scripts/wrf_common.sh
       scripts/wrf_verify.sh scripts/fetch_sources.sh scripts/submit_wrf_aarch64_template.sbatch)
for m in "${MODS[@]}"; do FILES+=("modules/${m}.sh"); done
# patches for aarch64 with Arm GNU / GNU and Open MPI, and the compiler-independent ones
while read -r f; do FILES+=("${f}"); done < <(
    git -C "${SRC_REPO}" ls-tree -r --name-only "${REF}" patch/wrf patch/wps patch/hdf5 patch/netcdf-fortran |
    grep -E '/(WRF-4\.[xz]-aarch64-(armgcc|gcc)-openmpi|WRF-da-rad-diags|WRF-tirpc|WPS-4\.6\+-aarch64-gfortran|WPS-4\.x-gfortran|WPS-mismatch-integer-iand|WPS-aarch64-(armgcc|gcc)-openmpi|hdf5-[0-9.]+|netcdf-fortran-[0-9.]+)\.patch$')

commit=$(git -C "${SRC_REPO}" rev-parse "${REF}^{commit}")
find "${DST}" -mindepth 1 ! -name README.md -delete 2>/dev/null || true
mkdir -p "${DST}"
git -C "${SRC_REPO}" archive "${commit}" "${FILES[@]}" | tar -x -C "${DST}"

re=$(IFS='|'; echo "${MODS[*]}")
git -C "${SRC_REPO}" show "${commit}:modules/modules.dep" | grep -E '^(armgcc|gcc)-openmpi:' |
    grep -E "(:|,)(${re})$" > "${DST}/modules/modules.dep"
missing=$(cut -d: -f2 "${DST}/modules/modules.dep" | tr ',' '\n' | sort -u |
    while read -r m; do [[ -f "${DST}/modules/${m}.sh" ]] || echo "${m}"; done)
[[ -z "${missing}" ]] || { echo "ERROR: modules.dep names modules that are not bundled: ${missing}" >&2; exit 1; }

cat > "${DST}/SOURCE" <<EOF
based on: https://github.com/aws-samples/aws-hpc-builder
ref: ${REF}
commit: ${commit}
files: $(find "${DST}" \( -type f -o -type l \) ! -name SOURCE ! -name README.md | wc -l | tr -d ' ')
EOF
echo "builder/ refreshed from ${commit}"
