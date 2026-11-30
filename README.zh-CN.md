# WRF on AWS Graviton Skills

[English](README.md) | 中文

在 AWS 上部署和运行 WRF 的 Agent Skills（及配套工具），只针对下面这一套组合：

| 层 | 选型 |
|--|--|
| 计算 | AWS Graviton4：c8g.16xlarge（不支持 EFA），c8g.24xlarge / c8g.48xlarge（支持 EFA） |
| 操作系统 | AWS ParallelCluster 官方 Amazon Linux 2023 arm64 AMI |
| 集群 | AWS ParallelCluster（Slurm） |
| 共享存储 | Amazon FSx for Lustre 2.15，所有节点挂到 `/fsx`；编译器、MPI、依赖库和 WRF 只装在 FSx 上 |
| 区域 | 全球区域和中国区（cn-north-1、cn-northwest-1） |

不覆盖 x86、Amazon Linux 2、本地盘安装，以及 ParallelCluster 以外的调度方式。

## 组成

| 目录 | 内容 | 状态 |
|--|--|--|
| `skills/wrf-fsx-stack-deploy/` | 把编译器、MPI、依赖库和 WRF/WPS/WRFDA/OBSGRID 编到 FSx 上并验收；编译引擎在其 `builder/` 下 | 在 c8g.16xlarge + FSx 和集群计算节点上实测 |
| `skills/wrf-pcluster-deploy/` | 按业务类型选队列，生成 ParallelCluster 配置，干跑校验，建集群，集群和 EFA 验收 | 已在宁夏实际建集群，`small`（c8g.16xlarge）和 `large`（c8g.24xlarge + EFA）队列验收全部通过 |
| `skills/wrf-run/` | 准备公开数据，用 Slurm 跑 Matthew 和 CONUS 12 km，测速度和扩展性，比较精度 | 经 Slurm 实测：Matthew（`small`）；CONUS 12 km 在 `small` 1 节点 0.499 s/步，`large` 1 节点 0.39–0.43 s/步、2 节点 0.20–0.26 s/步 |
| `iam/` | InfraForge 部署机的最小权限角色：策略、生成和切换脚本 | `plan` 已在测试账号验证；`create`/`attach` 未实际运行 |
| `benchmarks/` | Hurricane Matthew 和 NCAR CONUS 12 km 的精度、速度对比结果和工具 | 已完成两轮 |
| `docs/hpc-builder.md` | 内置编译引擎与 aws-hpc-builder 的关系，以及提给上游的改动 | — |
| `tools/sync-builder.sh` | 从 aws-hpc-builder 检出目录刷新 `builder/` | — |

三个 skill 的顺序：集群部署 → 在集群上编译软件栈 → 跑算例。还没有集群时，可以先用独立编译机把栈编到 FSx 上。

skill 采用 Agent Skills 格式（`SKILL.md` 加 `scripts/`、`references/`），可在 Kiro、Claude Code、Codex 中使用，
安装方法见 `skills/wrf-fsx-stack-deploy/references/install.md`。

## 依赖

本项目独立运行，不需要另外下载 aws-hpc-builder。编译引擎是 aws-hpc-builder（`hpc_build.sh`）中 WRF 栈用到的
部分，放在 `skills/wrf-fsx-stack-deploy/builder/`，与来源逐字节相同；来源 commit 见其中的 `SOURCE`，
与上游的关系见 `docs/hpc-builder.md`。

## 安全相关的默认行为

- 每个源码包解压前按 `builder/modules/sources.lock` 校验 SHA256；没有登记的包直接报错，只有把确切文件名写进
  `HPC_UNPINNED_SOURCES` 才放行。
- 下载校验 TLS 证书；Noah-MP 按 WRF 发布版本固定的 commit 检出。
- 生成的集群只允许 `--allowed-ssh-cidr`（必填）给出的网段或前缀列表访问 SSH，只用 IMDSv2，日志送 CloudWatch Logs。
- 节点设置 systemd-logind `RemoveIPC=no`，MPI 共享内存不会因登出被删（否则 EFA 作业可能卡住）。
- 编译、运行和数据目录必须属于使用它的用户，且所在路径不能被其他用户改动。

## 许可证

MIT-0，见 [LICENSE](LICENSE)。`skills/wrf-fsx-stack-deploy/builder/` 保留 aws-hpc-builder 的许可证（同为 MIT-0），
见 `builder/LICENSE`。
