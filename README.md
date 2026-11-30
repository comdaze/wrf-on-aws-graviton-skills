# WRF on AWS Graviton Skills

English | [中文](README.zh-CN.md)

Agent Skills (and supporting tools) for deploying and running WRF on AWS, for this one combination only:

| Layer | Choice |
|--|--|
| Compute | AWS Graviton4: c8g.16xlarge (no EFA), c8g.24xlarge / c8g.48xlarge (EFA) |
| Operating system | The official AWS ParallelCluster Amazon Linux 2023 arm64 AMI |
| Cluster | AWS ParallelCluster (Slurm) |
| Shared storage | Amazon FSx for Lustre 2.15, mounted at `/fsx` on every node; the compiler, MPI, libraries and WRF are installed only on FSx |
| Regions | Global regions and the AWS China regions (cn-north-1, cn-northwest-1) |

Not covered: x86, Amazon Linux 2, installs on local disks, and schedulers other than ParallelCluster.

## Contents

| Directory | What it does | Tested |
|--|--|--|
| `skills/wrf-fsx-stack-deploy/` | Builds the compiler, MPI, libraries and WRF/WPS/WRFDA/OBSGRID onto FSx and runs the acceptance check; the build engine is in its `builder/` | On c8g.16xlarge with FSx and on cluster compute nodes |
| `skills/wrf-pcluster-deploy/` | Picks queues from the workload, writes the ParallelCluster configuration, dry-runs it, creates the cluster, runs cluster and EFA acceptance | Real cluster in cn-northwest-1: acceptance passed on `small` (c8g.16xlarge) and `large` (c8g.24xlarge with EFA) |
| `skills/wrf-run/` | Stages public data, runs Hurricane Matthew and CONUS 12 km through Slurm, measures speed and scaling, compares accuracy | Through Slurm: Matthew on `small`; CONUS 12 km 0.499 s/step on 1 `small` node, 0.39–0.43 s/step on 1 `large` node, 0.20–0.26 s/step on 2 `large` nodes |
| `iam/` | Least-privilege role for an InfraForge deployment host: policy and scripts that create and attach it | `plan` tested in a test account; `create`/`attach` not run yet |
| `benchmarks/` | Accuracy and speed comparisons with Hurricane Matthew and NCAR CONUS 12 km, and the tools | Two rounds done |
| `docs/hpc-builder.md` | How the bundled build engine relates to aws-hpc-builder, and the changes proposed upstream | — |
| `tools/sync-builder.sh` | Refreshes `builder/` from an aws-hpc-builder checkout | — |

The skills are used in this order: deploy the cluster → build the software stack on the cluster → run cases.
Without a cluster, a standalone build instance can build the stack onto FSx first.

The skills follow the Agent Skills format (`SKILL.md` plus `scripts/` and `references/`) and work with Kiro,
Claude Code and Codex; see `skills/wrf-fsx-stack-deploy/references/install.md`. The skill instructions and
references are written in Chinese.

## Dependencies

The project runs on its own; it does not need a separate aws-hpc-builder checkout. The build engine is the part
of aws-hpc-builder (`hpc_build.sh`) that the WRF stack uses, kept byte for byte in
`skills/wrf-fsx-stack-deploy/builder/`. Its source commit is in `builder/SOURCE`; the relationship with upstream
is described in `docs/hpc-builder.md`.

## Security defaults

- Every source archive is checked against the SHA256 in `builder/modules/sources.lock` before it is extracted; an
  archive that is not listed stops the build unless its exact file name is in `HPC_UNPINNED_SOURCES`.
- Downloads verify TLS certificates; Noah-MP is checked out at the commit each WRF release pins.
- The generated cluster allows SSH only from the CIDR or prefix list given with `--allowed-ssh-cidr` (required),
  uses IMDSv2 only, and sends its logs to CloudWatch Logs.
- Nodes set systemd-logind `RemoveIPC=no`, so MPI shared memory survives logouts (without it, EFA jobs can hang).
- Build, run and data directories must belong to the user who uses them and sit in a path that other users
  cannot change.

## License

MIT-0, see [LICENSE](LICENSE). `skills/wrf-fsx-stack-deploy/builder/` keeps the license of aws-hpc-builder
(also MIT-0) in `builder/LICENSE`.
