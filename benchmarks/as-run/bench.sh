#!/bin/bash
# Compare four WRF 4.6.0 builds on one c8g.16xlarge (64 cores):
#   A  /fsx/wrf-stack/4.6.0              Arm GNU 13.2, -O2 (WRF default), dmpar
#   B  /fsx/hpcb-test (hpc_build)         Arm GNU 13.2, -Ofast -mcpu=neoverse-v2 + ArmPL, dm+sm
#   C  /fsx/wrf-cases/builds/sysgcc11     OS GCC 11.5,  -O2 (WRF default), dmpar
#   D  /fsx/wrf-cases/builds/wrf-O3-v2    Arm GNU 13.2, -O3 -mcpu=neoverse-v2, dmpar (A's libraries)
# Cases: Hurricane Matthew 27 km (accuracy, C and D added to the earlier A/B run) and
# NCAR CONUS 12 km v4.4 benchmark, 12 h, 600 steps (speed and accuracy), two runs per build.
set -uo pipefail
BENCH=/fsx/wrf-cases/bench
M=/fsx/wrf-cases/matthew
NP=${NP:-64}
LOG=$BENCH/bench.log
log() { echo "[$(TZ=Asia/Shanghai date '+%F %T')] $*" | tee -a $LOG; }
stage() { echo "$1" > $BENCH/stage; log "stage=$1"; }
clean() { env -i HOME=$HOME PATH=/usr/local/bin:/usr/bin:/bin bash --noprofile --norc -c "$1"; }

declare -A ENV WRFDIR
ENV[A]='source /fsx/wrf-stack/4.6.0/env.sh'
WRFDIR[A]=/fsx/wrf-stack/4.6.0/WRF
ENV[B]='source /fsx/hpcb-test/scripts/env.sh 0 0 >/dev/null 2>&1; export OMP_NUM_THREADS=1'
WRFDIR[B]=/fsx/hpcb-test/aarch64/armgcc/openmpi/WRF-4.6.0
ENV[C]='export PREFIX=/fsx/wrf-cases/builds/sysgcc11 ARM_GNU_VERSION=11.5.0; source /fsx/wrf-cases/builds/sysgcc11/env.sh'
WRFDIR[C]=/fsx/wrf-cases/builds/sysgcc11/WRF
ENV[D]='source /fsx/wrf-stack/4.6.0/env.sh'
WRFDIR[D]=/fsx/wrf-cases/builds/wrf-O3-v2/WRF

log "stack limit soft=$(ulimit -Ss) hard=$(ulimit -Hs)"
stage waiting-for-builds
for i in $(seq 1 180); do
    pgrep -u $(id -u) -f 'build-C-sysgcc|build-D-O3' > /dev/null || break
    sleep 30
done
for X in A B C D; do [ -x ${WRFDIR[$X]}/main/wrf.exe ] && log "build $X ready: $(readelf -p .comment ${WRFDIR[$X]}/main/wrf.exe | grep -oE 'GCC: \([^)]*\) [0-9.]+' | sort -u | tr '\n' ' ')" || log "build $X MISSING"; done

stage waiting-for-data
for i in $(seq 1 240); do [ -f $BENCH/data/conus.ok ] && break; sleep 30; done
[ -f $BENCH/data/conus.ok ] || { stage failed-no-data; exit 1; }
cd $BENCH/data
[ -d v4.4_bench_conus12km ] || tar xzf v4.4_bench_conus12km.tar.gz
log "conus data ready"

matthew_run() {  # $1 build
    local X=$1 d=$M/run-$1
    rm -rf $d; mkdir -p $d; cd $d
    ln -sf $M/wps-A/met_em.d01.* .
    clean "${ENV[$X]}; ulimit -s unlimited 2>/dev/null; W=${WRFDIR[$X]}
      for f in \$W/run/*; do case \$(basename \$f) in namelist.input|*.exe) ;; *) ln -sf \$f . ;; esac; done
      python3 $M/make_namelist.py \$W/test/em_real/namelist.input namelist.input met_em.d01.2016-10-06_00:00:00.nc
      mpirun -np 4 --bind-to core \$W/main/real.exe > real.out 2>&1 && mkdir -p real-rsl && mv rsl.* real-rsl/
      mpirun -np $NP --bind-to core --map-by core \$W/main/wrf.exe > wrf.out 2>&1" >> $LOG 2>&1
    grep -q 'SUCCESS COMPLETE WRF' $d/rsl.error.0000 2>/dev/null && log "Matthew $X ok" || log "Matthew $X FAILED"
}

conus_run() {  # $1 build $2 repeat
    local X=$1 d=$BENCH/run-$1-r$2 src=$BENCH/data/v4.4_bench_conus12km
    rm -rf $d; mkdir -p $d; cd $d
    ln -sf $src/wrfinput_d01 $src/wrfbdy_d01 .
    for f in $src/*.dat; do ln -sf $f .; done
    # compute-only: history at the end, no restart file
    sed -E -e 's/^( *history_interval_m *=).*/\1 720,/' -e 's/^( *restart_interval *=).*/\1 7200,/' $src/namelist.input > namelist.input
    clean "${ENV[$X]}; ulimit -s unlimited 2>/dev/null; W=${WRFDIR[$X]}
      for f in \$W/run/*; do b=\$(basename \$f); case \$b in namelist.input|*.exe) ;; *) [ -e \$b ] || ln -sf \$f . ;; esac; done
      t0=\$(date +%s.%N)
      mpirun -np $NP --bind-to core --map-by core \$W/main/wrf.exe > wrf.out 2>&1
      awk -v a=\$t0 -v b=\$(date +%s.%N) 'BEGIN {printf \"wall_seconds=%.1f\\n\", b - a}'" > $d/run.info 2>&1
    if grep -q 'SUCCESS COMPLETE WRF' $d/rsl.error.0000 2>/dev/null; then
        log "CONUS $X r$2 ok $(cat $d/run.info | tail -1) $(awk '/Timing for main/ {n++; if (n>1) {s+=$(NF-2); m++}} END {printf "steps=%d mean_step=%.4fs", n, s/m}' $d/rsl.error.0000)"
    else
        log "CONUS $X r$2 FAILED: $(tail -n 3 $d/rsl.error.0000 2>/dev/null | tr '\n' ' ')"
    fi
}

stage matthew
for X in C D; do [ -x ${WRFDIR[$X]}/main/wrf.exe ] && matthew_run $X; done

stage conus
for r in 1 2; do
    for X in A B C D; do [ -x ${WRFDIR[$X]}/main/wrf.exe ] && conus_run $X $r; done
done

stage compare
cd $BENCH
R=$BENCH/results.txt
{
    echo "### CONUS 12 km, 12 h, $NP MPI ranks on $(hostname -s), $(nproc) cores"
    printf '%-6s %10s %10s %14s %14s\n' build run wall_s mean_step_s steps
    for X in A B C D; do for r in 1 2; do
        f=$BENCH/run-$X-r$r/rsl.error.0000
        [ -f $f ] || continue
        printf '%-6s %10s %10s %14s %14s\n' $X r$r "$(grep -oE 'wall_seconds=[0-9.]+' run-$X-r$r/run.info | cut -d= -f2 | cut -c1-7)" \
            "$(awk '/Timing for main/ {n++; if (n>1) {s+=$(NF-2); m++}} END {if (m) printf "%.4f", s/m}' $f)" "$(grep -c 'Timing for main' $f)"
    done; done
    for X in B C D; do
        a=$BENCH/run-A-r1/wrfout_d01_2019-11-27_00:00:00; b=$BENCH/run-$X-r1/wrfout_d01_2019-11-27_00:00:00
        [ -f $a ] && [ -f $b ] || continue
        echo; echo "### CONUS final fields, A vs $X"
        clean "${ENV[A]}; $M/compare $a $b fld"
    done
    echo; echo "### CONUS run-to-run, A r1 vs A r2"
    clean "${ENV[A]}; $M/compare $BENCH/run-A-r1/wrfout_d01_2019-11-27_00:00:00 $BENCH/run-A-r2/wrfout_d01_2019-11-27_00:00:00 fld" | tail -n 1
    echo; echo "### CONUS A vs NCAR reference (WRF 4.4, GNU, 144 ranks)"
    clean "${ENV[A]}; $M/compare $BENCH/data/v4.4_bench_conus12km/wrfout_d01_2019-11-27_00:00:00.gnu $BENCH/run-A-r1/wrfout_d01_2019-11-27_00:00:00 fld"
    for X in B C D; do
        [ -f $M/run-$X/wrfout_d01_2016-10-06_00:00:00 ] || continue
        echo; echo "### Matthew 48 h, A vs $X"
        clean "${ENV[A]}; $M/compare $M/run-A/wrfout_d01_2016-10-06_00:00:00 $M/run-$X/wrfout_d01_2016-10-06_00:00:00 wrf"
    done
} > $R 2>&1
log "results in $R"
stage done
