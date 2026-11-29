#!/bin/bash
# Second round, after the PR changes (HPC_OPT_PROFILE, NetCDF-C with HDF5):
#   I  /fsx/hpcb-ieee  hpc_build default profile ieee: dmpar, -O3 -mcpu=neoverse-v2
#   F  /fsx/hpcb-fast  hpc_build profile fast: dm+sm, -Ofast + ArmPL + -fno-stack-arrays
# Runs with the node's default stack limit (no ulimit -s unlimited) and the original NetCDF-4
# CONUS inputs, so both fixes are exercised. Reference builds A and D come from round one.
set -uo pipefail
BENCH=/fsx/wrf-cases/bench
M=/fsx/wrf-cases/matthew
NP=64
LOG=$BENCH/bench2.log
log() { echo "[$(TZ=Asia/Shanghai date '+%F %T')] $*" | tee -a $LOG; }
stage() { echo "$1" > $BENCH/stage2; log "stage=$1"; }
clean() { env -i HOME=$HOME PATH=/usr/local/bin:/usr/bin:/bin bash --noprofile --norc -c "$1"; }
declare -A ENV WRFDIR PFX
PFX[I]=/fsx/hpcb-ieee; PFX[F]=/fsx/hpcb-fast
for X in I F; do
    ENV[$X]="source ${PFX[$X]}/scripts/env.sh 0 0 >/dev/null 2>&1; export OMP_NUM_THREADS=1"
    WRFDIR[$X]=${PFX[$X]}/aarch64/armgcc/openmpi/WRF-4.6.0
done
ENV_A='source /fsx/wrf-stack/4.6.0/env.sh'

log "stack limit soft=$(ulimit -Ss) hard=$(ulimit -Hs) (left at the node default on purpose)"
stage waiting-for-builds
for i in $(seq 1 240); do
    pgrep -u $(id -u) -f 'run-test.sh' > /dev/null || break
    sleep 30
done
for X in I F; do
    log "build $X: $(grep -E '^\[' /home/ec2-user/hpcb-$([ $X = I ] && echo ieee || echo fast)/run-test.log | tr '\n' ' ')"
    log "build $X flags: $(grep -E '^(FCOPTIM|LDFLAGS_LOCAL)' ${WRFDIR[$X]}/configure.wrf 2>/dev/null | tr -s ' ' | tr '\n' ' ')"
done

stage verify
for X in I F; do
    clean "PREFIX=${PFX[$X]} REPORT=$BENCH/verify-$X.log ${PFX[$X]}/scripts/wrf_verify.sh" > /dev/null 2>&1
    log "verify $X rc=$? $(grep -E '^(PASSED|FAILURES)' $BENCH/verify-$X.log | tr '\n' ' ')"
done

stage matthew
for X in I F; do
    [ -x ${WRFDIR[$X]}/main/wrf.exe ] || continue
    d=$M/run-$X; rm -rf $d; mkdir -p $d; cd $d
    ln -sf $M/wps-A/met_em.d01.* .
    clean "${ENV[$X]}; W=${WRFDIR[$X]}
      for f in \$W/run/*; do case \$(basename \$f) in namelist.input|*.exe) ;; *) ln -sf \$f . ;; esac; done
      python3 $M/make_namelist.py \$W/test/em_real/namelist.input namelist.input met_em.d01.2016-10-06_00:00:00.nc
      mpirun -np 4 --bind-to core \$W/main/real.exe > real.out 2>&1 && mkdir -p real-rsl && mv rsl.* real-rsl/
      mpirun -np $NP --bind-to core --map-by core \$W/main/wrf.exe > wrf.out 2>&1" >> $LOG 2>&1
    grep -q 'SUCCESS COMPLETE WRF' $d/rsl.error.0000 2>/dev/null && log "Matthew $X ok" || log "Matthew $X FAILED: $(tail -n 2 $d/rsl.error.0000 2>/dev/null | tr '\n' ' ') $(grep -m1 -i 'signal' $d/wrf.out)"
done

stage conus
S=$BENCH/data/v4.4_bench_conus12km
for r in 1 2; do for X in I F; do
    [ -x ${WRFDIR[$X]}/main/wrf.exe ] || continue
    d=$BENCH/run-$X-r$r; rm -rf $d; mkdir -p $d; cd $d
    ln -sf $S/wrfinput_d01 $S/wrfbdy_d01 .      # original NetCDF-4 inputs
    for f in $S/*.dat; do ln -sf $f .; done
    sed -E -e 's/^( *history_interval_m *=).*/\1 720,/' -e 's/^( *restart_interval *=).*/\1 7200,/' $S/namelist.input > namelist.input
    clean "${ENV[$X]}; W=${WRFDIR[$X]}
      for f in \$W/run/*; do b=\$(basename \$f); case \$b in namelist.input|*.exe) ;; *) [ -e \$b ] || ln -sf \$f . ;; esac; done
      t0=\$(date +%s.%N)
      mpirun -np $NP --bind-to core --map-by core \$W/main/wrf.exe > wrf.out 2>&1
      awk -v a=\$t0 -v b=\$(date +%s.%N) 'BEGIN {printf \"wall_seconds=%.1f\\n\", b - a}'" > $d/run.info 2>&1
    if grep -q 'SUCCESS COMPLETE WRF' $d/rsl.error.0000 2>/dev/null; then
        log "CONUS $X r$r ok $(tail -1 $d/run.info) $(awk '/Timing for main/ {n++; if (n>1) {s+=$(NF-2); m++}} END {printf "steps=%d mean_step=%.4fs", n, s/m}' $d/rsl.error.0000)"
    else
        log "CONUS $X r$r FAILED: $(tail -n 2 $d/rsl.error.0000 2>/dev/null | tr '\n' ' ') $(grep -m1 -i 'signal' $d/wrf.out)"
    fi
done; done

stage compare
R=$BENCH/results2.txt
{
    echo "### CONUS 12 km, 12 h, $NP MPI ranks, NetCDF-4 inputs, stack limit $(ulimit -Ss) KB"
    printf '%-6s %10s %10s %14s %14s\n' build run wall_s mean_step_s steps
    for X in A D B I F; do for r in 1 2; do
        f=$BENCH/run-$X-r$r/rsl.error.0000; [ -f $f ] || continue
        printf '%-6s %10s %10s %14s %14s\n' $X r$r "$(grep -oE 'wall_seconds=[0-9.]+' $BENCH/run-$X-r$r/run.info | cut -d= -f2)" \
            "$(awk '/Timing for main/ {n++; if (n>1) {s+=$(NF-2); m++}} END {if (m) printf "%.4f", s/m}' $f)" "$(grep -c 'Timing for main' $f)"
    done; done
    for pair in "A I" "D I" "A F" "B F"; do
        set -- $pair
        a=$BENCH/run-$1-r1/wrfout_d01_2019-11-27_00:00:00; b=$BENCH/run-$2-r1/wrfout_d01_2019-11-27_00:00:00
        [ -f $a ] && [ -f $b ] || continue
        echo; echo "### CONUS final fields, $1 vs $2"
        clean "$ENV_A; $M/compare $a $b fld" | grep -vE '^(A|B)='
    done
    for X in I F; do
        [ -f $M/run-$X/wrfout_d01_2016-10-06_00:00:00 ] || continue
        echo; echo "### Matthew 48 h, A vs $X"
        clean "$ENV_A; $M/compare $M/run-A/wrfout_d01_2016-10-06_00:00:00 $M/run-$X/wrfout_d01_2016-10-06_00:00:00 wrf" | grep -vE '^(A|B)='
    done
} > $R 2>&1
log "results in $R"
stage done
