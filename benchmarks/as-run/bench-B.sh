#!/bin/bash
# Build B (hpc_build) has NetCDF-C without HDF5, so it cannot open the NetCDF-4 benchmark
# inputs. Convert wrfinput_d01/wrfbdy_d01 losslessly to CDF5 with build A's nccopy and run B
# on those. The per-step timing excludes input reading, so B stays comparable to A/C/D.
set -uo pipefail
BENCH=/fsx/wrf-cases/bench
M=/fsx/wrf-cases/matthew
NP=64
LOG=$BENCH/bench.log
log() { echo "[$(TZ=Asia/Shanghai date '+%F %T')] $*" | tee -a $LOG; }
clean() { env -i HOME=$HOME PATH=/usr/local/bin:/usr/bin:/bin bash --noprofile --norc -c "$1"; }
ENV_A='source /fsx/wrf-stack/4.6.0/env.sh'
ENV_B='source /fsx/hpcb-test/scripts/env.sh 0 0 >/dev/null 2>&1; export OMP_NUM_THREADS=1'
WB=/fsx/hpcb-test/aarch64/armgcc/openmpi/WRF-4.6.0

for i in $(seq 1 60); do [ "$(cat $BENCH/stage)" = done ] && break; sleep 20; done
log "B rerun: converting NetCDF-4 inputs to CDF5"
S=$BENCH/data/v4.4_bench_conus12km
C5=$BENCH/data/conus-cdf5
mkdir -p $C5
clean "$ENV_A; nccopy -k cdf5 $S/wrfinput_d01 $C5/wrfinput_d01 && nccopy -k cdf5 $S/wrfbdy_d01 $C5/wrfbdy_d01 && ncdump -k $C5/wrfinput_d01" >> $LOG 2>&1
for r in 1 2; do
    d=$BENCH/run-B-r$r
    rm -rf $d; mkdir -p $d; cd $d
    ln -sf $C5/wrfinput_d01 $C5/wrfbdy_d01 .
    for f in $S/*.dat; do ln -sf $f .; done
    sed -E -e 's/^( *history_interval_m *=).*/\1 720,/' -e 's/^( *restart_interval *=).*/\1 7200,/' $S/namelist.input > namelist.input
    clean "$ENV_B; ulimit -s unlimited 2>/dev/null
      for f in $WB/run/*; do b=\$(basename \$f); case \$b in namelist.input|*.exe) ;; *) [ -e \$b ] || ln -sf \$f . ;; esac; done
      t0=\$(date +%s.%N)
      mpirun -np $NP --bind-to core --map-by core $WB/main/wrf.exe > wrf.out 2>&1
      awk -v a=\$t0 -v b=\$(date +%s.%N) 'BEGIN {printf \"wall_seconds=%.1f\\n\", b - a}'" > $d/run.info 2>&1
    if grep -q 'SUCCESS COMPLETE WRF' $d/rsl.error.0000 2>/dev/null; then
        log "CONUS B r$r ok (CDF5 inputs) $(tail -1 $d/run.info) $(awk '/Timing for main/ {n++; if (n>1) {s+=$(NF-2); m++}} END {printf "steps=%d mean_step=%.4fs", n, s/m}' $d/rsl.error.0000)"
    else
        log "CONUS B r$r FAILED: $(tail -n 3 $d/rsl.error.0000 2>/dev/null | tr '\n' ' ')"
    fi
done

R=$BENCH/results.txt
{
    echo; echo "### CONUS B (CDF5 inputs) timing"
    for r in 1 2; do
        f=$BENCH/run-B-r$r/rsl.error.0000
        printf '%-6s %10s %10s %14s %14s\n' B r$r "$(grep -oE 'wall_seconds=[0-9.]+' $BENCH/run-B-r$r/run.info | cut -d= -f2)" \
            "$(awk '/Timing for main/ {n++; if (n>1) {s+=$(NF-2); m++}} END {if (m) printf "%.4f", s/m}' $f)" "$(grep -c 'Timing for main' $f)"
    done
    echo; echo "### CONUS final fields, A vs B"
    clean "$ENV_A; $M/compare $BENCH/run-A-r1/wrfout_d01_2019-11-27_00:00:00 $BENCH/run-B-r1/wrfout_d01_2019-11-27_00:00:00 fld"
} >> $R 2>&1
log "B rerun finished; results appended to $R"
echo done-b > $BENCH/stage-b
