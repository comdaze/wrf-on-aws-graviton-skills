#!/bin/bash
# D: WRF 4.6.0 dmpar with Arm GNU 13.2 and FCOPTIM = -O3 -mcpu=neoverse-v2 -funroll-loops,
# linked against the libraries of build A (/fsx/wrf-stack/4.6.0), so only the WRF flags differ.
set -Eeo pipefail
D=/fsx/wrf-cases/builds/wrf-O3-v2
source /fsx/wrf-stack/4.6.0/env.sh
rm -rf $D && mkdir -p $D && cd $D
tar xzf /fsx/wrf-stack/src-cache-e2e/WRF-v4.6.0.tar.gz && mv WRFV4.6.0 WRF && cd WRF
printf '1\n1\n' | ./configure > configure-menu.log 2>&1
row=$(grep -E '^[[:space:]]*1\.[[:space:]]+\(serial\).*GNU \(gfortran/gcc\)' configure-menu.log | head -n1)
choice=$(grep -oE '[0-9]+\.[[:space:]]+\(dmpar\)' <<< "$row" | grep -oE '^[0-9]+')
echo "dmpar choice=$choice"
printf '%s\n1\n' "$choice" | ./configure > configure.log 2>&1
sed -i -E 's|^FCOPTIM[[:space:]]*=.*|FCOPTIM         =       -O3 -mcpu=neoverse-v2 -funroll-loops|' configure.wrf
rp="-Wl,-rpath,${WRF_STACK_DEPS}/lib -Wl,-rpath,${WRF_STACK_DEPS}/lib64 -Wl,-rpath,$(dirname $(gfortran -print-file-name=libgfortran.so))"
sed -i -E "/^LDFLAGS_LOCAL[[:space:]]*=/ s|$| ${rp}|" configure.wrf
grep -E '^(FCOPTIM|LDFLAGS_LOCAL|DM_FC|SFC)' configure.wrf
for j in 24 24 1; do
    [ -x main/wrf.exe ] && break
    ./compile -j $j em_real > compile-j$j.log 2>&1 || true
done
test -x main/wrf.exe && test -x main/real.exe
echo "D build done"
