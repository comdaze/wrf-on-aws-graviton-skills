#!/usr/bin/env bash
# Cluster acceptance for a WRF ParallelCluster cluster. Run on the head node as a cluster user
# (for example ec2-user), after the WRF stack exists under PREFIX:
#
#   cluster-acceptance.sh submit [--efa-queue <q>]...   one wrf_verify.sh job per queue, plus a
#                                                       two-node EFA job on each --efa-queue
#   cluster-acceptance.sh report <dir>                  summarise the results of a submit run
#
# Each queue scales up at least one node, and every --efa-queue two nodes, so the run is billed
# for those instances until ScaledownIdletime after the jobs finish.
set -Eeuo pipefail

PREFIX=${PREFIX:-/fsx}
CMD=${1:-}
shift || true

submit() {
    local efa_queues=() q
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --efa-queue) efa_queues+=("$2"); shift 2 ;;
            *) echo "unknown argument: $1" >&2; exit 2 ;;
        esac
    done
    command -v sbatch >/dev/null || { echo "ERROR: run on the head node (sbatch not found)" >&2; exit 1; }
    [[ -x "${PREFIX}/scripts/wrf_verify.sh" ]] || { echo "ERROR: ${PREFIX}/scripts/wrf_verify.sh missing; build the stack first" >&2; exit 1; }
    # created by mktemp: a fresh directory owned by this user, so nobody else can have prepared
    # (or later swap) the job script and the binary that run from it
    [[ -d "${PREFIX}/log" && "$(stat -c %u "${PREFIX}/log")" == "$(id -u)" ]] ||
        { echo "ERROR: ${PREFIX}/log must exist and belong to $(id -un) (the user who built the stack)" >&2; exit 1; }
    local dir
    dir=$(mktemp -d "${PREFIX}/log/acceptance-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
    chmod 0755 "${dir}"
    mapfile -t queues < <(sinfo -h -o '%R' | sort -u)
    for q in "${queues[@]}"; do
        sbatch --parsable -p "${q}" -N 1 --exclusive -J "accept-${q}" -o "${dir}/verify-${q}.out" \
            --wrap "PREFIX=${PREFIX} REPORT=${dir}/verify-${q}.log ${PREFIX}/scripts/wrf_verify.sh" > "${dir}/verify-${q}.jobid"
        echo "queue ${q}: wrf_verify.sh job $(cat "${dir}/verify-${q}.jobid")"
    done
    for q in "${efa_queues[@]+"${efa_queues[@]}"}"; do
        printf '%s\n' "${queues[@]}" | grep -qx "${q}" || { echo "ERROR: no queue ${q}" >&2; exit 1; }
        cat > "${dir}/efa-${q}.sbatch" <<EOF
#!/bin/bash
#SBATCH -p ${q}
#SBATCH -N 2
#SBATCH --ntasks-per-node=1
#SBATCH --exclusive
#SBATCH -J accept-efa-${q}
#SBATCH -o ${dir}/efa-${q}.out
source ${PREFIX}/scripts/env.sh 0 0 > /dev/null 2>&1
set -x
srun --ntasks-per-node=1 bash -c 'echo "\$(hostname -s) efa devices: \$(/opt/amazon/efa/bin/fi_info -p efa -t FI_EP_RDM 2>/dev/null | grep -c "provider: efa")"'
cat > ${dir}/efa_pingpong.c <<'SRC'
#include <mpi.h>
#include <stdio.h>
int main(int argc, char **argv) {
    int rank, n = 1000; char host[MPI_MAX_PROCESSOR_NAME]; int len; static char buf[1 << 20];
    MPI_Init(&argc, &argv); MPI_Comm_rank(MPI_COMM_WORLD, &rank); MPI_Get_processor_name(host, &len);
    double t = MPI_Wtime();
    for (int i = 0; i < n; i++) {
        if (rank == 0) { MPI_Send(buf, 8, MPI_CHAR, 1, 0, MPI_COMM_WORLD); MPI_Recv(buf, 8, MPI_CHAR, 1, 0, MPI_COMM_WORLD, MPI_STATUS_IGNORE); }
        else { MPI_Recv(buf, 8, MPI_CHAR, 0, 0, MPI_COMM_WORLD, MPI_STATUS_IGNORE); MPI_Send(buf, 8, MPI_CHAR, 0, 0, MPI_COMM_WORLD); }
    }
    double lat = (MPI_Wtime() - t) / (2.0 * n) * 1e6;
    t = MPI_Wtime();
    for (int i = 0; i < 100; i++) {
        if (rank == 0) MPI_Send(buf, sizeof buf, MPI_CHAR, 1, 1, MPI_COMM_WORLD);
        else MPI_Recv(buf, sizeof buf, MPI_CHAR, 0, 1, MPI_COMM_WORLD, MPI_STATUS_IGNORE);
    }
    MPI_Barrier(MPI_COMM_WORLD);
    double bw = 100.0 * sizeof buf / (MPI_Wtime() - t) / 1e9;
    if (rank == 0) printf("PINGPONG host=%s latency_us=%.2f bandwidth_GBps=%.2f\\n", host, lat, bw);
    MPI_Finalize(); return 0;
}
SRC
mpicc -O2 ${dir}/efa_pingpong.c -o ${dir}/efa_pingpong-${q}
# force the OFI/EFA path: fails instead of silently falling back to TCP
mpirun -np 2 --map-by node --mca pml cm --mca mtl ofi -x FI_PROVIDER=efa ${dir}/efa_pingpong-${q} && echo EFA_RUN_OK
EOF
        sbatch --parsable "${dir}/efa-${q}.sbatch" > "${dir}/efa-${q}.jobid"
        echo "queue ${q}: two-node EFA job $(cat "${dir}/efa-${q}.jobid")"
    done
    echo "results: ${dir}    summary when the jobs finish: $0 report ${dir}"
}

report() {
    local dir=${1:?usage: report <dir>} f q failed=0
    for f in "${dir}"/verify-*.jobid; do
        q=$(basename "${f}" .jobid); q=${q#verify-}
        if [[ -f "${dir}/verify-${q}.log" ]]; then
            printf '%-20s %s\n' "${q}" "$(grep -E '^(PASSED|FAILURES)=' "${dir}/verify-${q}.log" | tr '\n' ' ' || true)"
            # no FAIL lines is the normal case; grep's status must not end the loop (set -e, pipefail)
            { grep -E '^FAIL:' "${dir}/verify-${q}.log" || true; } | sed 's/^/    /'
            grep -q '^FAILURES=0' "${dir}/verify-${q}.log" || failed=1
        else
            printf '%-20s %s\n' "${q}" "no report yet (job $(cat "${f}"): $(squeue -h -j "$(cat "${f}")" -o %T 2>/dev/null || echo finished))"
            failed=1
        fi
    done
    for f in "${dir}"/efa-*.out; do
        [[ -e "${f}" ]] || continue
        q=$(basename "${f}" .out); q=${q#efa-}
        printf '%-20s EFA: %s\n' "${q}" "$({ grep -hE 'efa devices|PINGPONG|EFA_RUN_OK' "${f}" || true; } | { grep -v '^+' || true; } | tr '\n' ' ')"
        grep -q EFA_RUN_OK "${f}" || failed=1
    done
    return "${failed}"
}

case "${CMD}" in
    submit) submit "$@" ;;
    report) report "$@" ;;
    *) sed -n '2,10p' "$0"; exit 2 ;;
esac
