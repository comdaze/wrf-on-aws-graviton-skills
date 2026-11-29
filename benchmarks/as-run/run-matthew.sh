#!/bin/bash
# Hurricane Matthew (NCAR WRF tutorial, GFS 1 degree, 2016-10-06_00 to 2016-10-08_00, 27 km)
# run with two WRF 4.6.0 builds on the same inputs:
#   A = /fsx/wrf-stack/4.6.0  (skill build, WRF default flags -O2, dmpar)
#   B = /fsx/hpcb-test        (hpc_build, -Ofast -mcpu=neoverse-v2 + ArmPL, dm+sm)
set -uo pipefail
C=/fsx/wrf-cases/matthew
LOG=$C/run.log
NP=${NP:-64}
log() { echo "[$(TZ=Asia/Shanghai date '+%F %T')] $*" | tee -a $LOG; }
stage() { echo "$1" > $C/stage; log "stage=$1"; }

ENV_A='source /fsx/wrf-stack/4.6.0/env.sh'
ENV_B='source /fsx/hpcb-test/scripts/env.sh 0 0 >/dev/null 2>&1; export WRF_DIR=/fsx/hpcb-test/aarch64/armgcc/openmpi/WRF-4.6.0 WPS_DIR=/fsx/hpcb-test/aarch64/armgcc/openmpi/WRF-4.6.0/WPS-4.6.0 OMP_NUM_THREADS=1; ulimit -s unlimited'
clean() { env -i HOME=$HOME PATH=/usr/local/bin:/usr/bin:/bin bash --noprofile --norc -c "$1"; }

stage unpack
cd $C/data
[ -d matthew ] || tar xzf matthew_1deg.tar.gz
[ -d WPS_GEOG_LOW_RES ] || tar xzf geog_low_res_mandatory.tar.gz
ls matthew/*.grib2 | wc -l | xargs -I{} log "grib2 files: {}"
cd $C && clean "$ENV_A; gfortran \$(nf-config --fflags) compare.f90 -o compare \$(nf-config --flibs)" >> $LOG 2>&1 && log "compare tool built" || log "WARN: compare tool did not compile"

wps_run() {   # $1=label $2=env
    local d=$C/wps-$1
    rm -rf $d; mkdir -p $d; cd $d
    clean "$2; cat > namelist.wps <<NL
&share
 wrf_core = 'ARW', max_dom = 1,
 start_date = '2016-10-06_00:00:00', end_date = '2016-10-08_00:00:00',
 interval_seconds = 21600,
/
&geogrid
 parent_id = 1, parent_grid_ratio = 1, i_parent_start = 1, j_parent_start = 1,
 e_we = 91, e_sn = 100, geog_data_res = 'lowres', dx = 27000, dy = 27000,
 map_proj = 'mercator', ref_lat = 28.00, ref_lon = -75.00,
 truelat1 = 30.0, truelat2 = 60.0, stand_lon = -75.0,
 geog_data_path = '$C/data/WPS_GEOG_LOW_RES',
 opt_geogrid_tbl_path = '\$WPS_DIR/geogrid/',
/
&ungrib
 out_format = 'WPS', prefix = 'FILE',
/
&metgrid
 fg_name = 'FILE', opt_metgrid_tbl_path = '\$WPS_DIR/metgrid/',
/
NL
    set -e
    t0=\$(date +%s)
    mpirun -np 2 \$WPS_DIR/geogrid.exe > geogrid.out 2>&1
    ln -sf \$WPS_DIR/ungrib/Variable_Tables/Vtable.GFS Vtable
    \$WPS_DIR/link_grib.csh $C/data/matthew/fnl_
    \$WPS_DIR/ungrib.exe > ungrib.out 2>&1
    mpirun -np 2 \$WPS_DIR/metgrid.exe > metgrid.out 2>&1
    echo wps_seconds=\$(( \$(date +%s) - t0 ))
    grep -h 'Successful completion' geogrid.out ungrib.out metgrid.out | wc -l" >> $LOG 2>&1
    local rc=$?
    log "WPS $1 rc=$rc geo_em=$(ls geo_em.d01.nc 2>/dev/null | wc -l) met_em=$(ls met_em.d01.* 2>/dev/null | wc -l)"
    return $rc
}

wrf_run() {   # $1=label $2=env  (inputs: met_em from WPS A)
    local d=$C/run-$1
    rm -rf $d; mkdir -p $d; cd $d
    ln -sf $C/wps-A/met_em.d01.* .
    clean "$2; for f in \$WRF_DIR/run/*; do case \$(basename \$f) in namelist.input|*.exe) ;; *) ln -sf \$f . ;; esac; done
    python3 $C/make_namelist.py \$WRF_DIR/test/em_real/namelist.input namelist.input met_em.d01.2016-10-06_00:00:00.nc
    set -e
    t0=\$(date +%s)
    mpirun -np 4 --bind-to core \$WRF_DIR/main/real.exe > real.out 2>&1
    grep -q 'SUCCESS COMPLETE REAL_EM' rsl.error.0000 && echo real_ok
    mkdir -p real-rsl && mv rsl.* real-rsl/
    t1=\$(date +%s)
    mpirun -np $NP --bind-to core --map-by core \$WRF_DIR/main/wrf.exe > wrf.out 2>&1
    t2=\$(date +%s)
    echo real_seconds=\$(( t1 - t0 )) wrf_seconds=\$(( t2 - t1 ))
    grep -q 'SUCCESS COMPLETE WRF' rsl.error.0000 && echo wrf_ok" >> $LOG 2>&1
    local rc=$?
    log "WRF $1 rc=$rc wrfout=$(ls wrfout_d01_* 2>/dev/null | wc -l) $(grep -c 'Timing for main' rsl.error.0000 2>/dev/null) steps"
    return $rc
}

log "stack limit soft=$(ulimit -Ss) hard=$(ulimit -Hs)"
if [ "${SKIP_WPS:-0}" != 1 ]; then
stage wps-A; wps_run A "$ENV_A" || { stage failed-wps-A; exit 1; }
stage wps-B; wps_run B "$ENV_B" || { stage failed-wps-B; exit 1; }
fi
stage wrf-A; wrf_run A "$ENV_A" || { stage failed-wrf-A; exit 1; }
stage wrf-B; wrf_run B "$ENV_B" || { stage failed-wrf-B; exit 1; }

stage compare
cd $C
[ -x compare ] || clean "$ENV_A; gfortran \$(nf-config --fflags) compare.f90 -o compare \$(nf-config --flibs)" >> $LOG 2>&1
{
  echo "== met_em A vs B (WPS outputs, first and last time)"
  for t in 2016-10-06_00:00:00 2016-10-08_00:00:00; do clean "$ENV_A; $C/compare wps-A/met_em.d01.$t.nc wps-B/met_em.d01.$t.nc met"; done
  echo "== wrfout A vs B"
  clean "$ENV_A; $C/compare run-A/wrfout_d01_2016-10-06_00:00:00 run-B/wrfout_d01_2016-10-06_00:00:00 wrf"
  for r in A B; do
    printf 'timing %s: ' $r; awk '/Timing for main/ {s+=$(NF-2); n++} END {printf "steps=%d mean=%.4f s/step total=%.1f s\n", n, s/n, s}' run-$r/rsl.error.0000
  done
} > $C/compare.txt 2>&1
cat $C/compare.txt >> $LOG
stage done
