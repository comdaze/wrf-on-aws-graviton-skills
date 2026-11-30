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
| `skills/wrf-run/` | Stages public data, runs Hurricane Matthew and CONUS 12 km through Slurm, measures speed and scaling, compares accuracy | Through Slurm: Matthew on `small`; CONUS 12 km (median of 3) 0.488 s/step on 1 `small` node, 0.387 s/step on 1 `large` node, 0.201 s/step on 2 `large` nodes |
| `docs/benchmarks.md` | Measured results: compiler options (speed and accuracy) and multi-node scaling | — |
The skills are used in this order: deploy the cluster → build the software stack on the cluster → run cases.
Without a cluster, a standalone build instance can build the stack onto FSx first.

The skills follow the Agent Skills format (`SKILL.md` plus `scripts/` and `references/`) and work with Kiro,
Claude Code and Codex; see `skills/wrf-fsx-stack-deploy/references/install.md`. The skill instructions and
references are written in Chinese.

## Test coverage

Tested end to end in cn-northwest-1 (ParallelCluster 3.16, Amazon Linux 2023, FSx for Lustre 2.15, S3 source cache):
cluster creation from the generated configuration, the full stack build on a compute node, acceptance on a
c8g.16xlarge queue and a c8g.24xlarge EFA queue, Hurricane Matthew, and CONUS 12 km on 1 and 2 nodes.

Not covered yet:
- Global regions, and downloads straight from upstream sites (all builds used the S3 source cache); the Noah-MP
  checkout by commit is only used when building from a tag archive.
- Creating a new FSx file system (an existing one was reused), the c8g.48xlarge `large` preset, a standalone build
  instance with the dedicated client security group, the `fast` profile with `--stack-unlimited`, and
  `stage-data.sh fetch` from NCAR.
- WRFDA and OBSGRID runs with public data (`wrf_verify.sh` reports them as NOT_VERIFIED).

## Security defaults

- The builder has one path only: aarch64 (Graviton) + Arm Compiler for Linux (`armgcc`) + Open MPI. Other
  compilers and MPIs were removed with their unchecked downloads; `hpc_build.sh` rejects other `-c`/`-i` values
  and checks `-p`, `-M` and the environment values that reach root commands before it runs anything.
- Every source archive is checked against the SHA256 in `builder/modules/sources.lock` before it is extracted; an
  archive that is not listed stops the build unless its exact file name is in `HPC_UNPINNED_SOURCES`.
- Downloads verify TLS certificates; Noah-MP is checked out at the commit each WRF release pins.
- The generated cluster allows SSH only from the CIDR or prefix list given with `--allowed-ssh-cidr` (required;
  `0.0.0.0/0` and `::/0`, also inside a prefix list, whose entries are read with the AWS CLI, are refused unless
  `--allow-ssh-from-anywhere` is given), uses IMDSv2 only, and sends its
  logs to CloudWatch Logs. Only administrators should be able to write the S3 object of `node-bootstrap.sh`, which
  every node runs as root (see `wrf-pcluster-deploy/references/iam.md`).
- The FSx and its clients use dedicated security groups (never the VPC default group) whose rules take security
  group IDs as sources, not CIDRs or prefix lists; `fsx-precheck.sh` fails otherwise. `/fsx` is mounted
  `nosuid,nodev` on standalone nodes; on ParallelCluster nodes `node-bootstrap.sh` remounts it for the current boot.
- Nodes set systemd-logind `RemoveIPC=no`, so MPI shared memory survives logouts (without it, EFA jobs can hang).
- Build, run and data directories must belong to the user who uses them and sit in a path that other users
  cannot change. The stack PREFIX itself must belong to root and not be group/world writable (no sticky-bit exception; on a 1777 `/fsx` use a dedicated directory such as `/fsx/wrf-stack/4.6.0`), and so must every directory above it unless sticky; existing build paths below it (`scripts`, `aarch64`, `src-cache`, `log`, `spooler`) are checked before the build, and `verify` refuses to run an unsafe `wrf_verify.sh`. Directory trees that are read or copied (skill copy, case data, smoke case) must not contain symlinks.
  The skill copy (e.g. `/fsx/src/wrf-skills`, outside PREFIX) must belong to root or the build user; unless it is a
  git clone, the build also requires `HPC_BUILDER_SHA256`, the builder digest `package-skills.sh` prints, and refuses
  a copy that differs. `package-skills.sh` refuses links inside the skills, so no outside file is packed. Case data
  must carry the `stage-data.sh` marker and belong to the user who runs the case, or to root.

## License

MIT-0, see [LICENSE](LICENSE).

## Acknowledgements

The build engine in `skills/wrf-fsx-stack-deploy/builder/` is derived from
[aws-hpc-builder](https://github.com/aws-samples/aws-hpc-builder) (MIT-0, license kept in `builder/LICENSE`).
