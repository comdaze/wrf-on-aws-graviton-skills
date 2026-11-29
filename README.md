# WRF on AWS Graviton

在 AWS 上部署和运行 WRF 的交付方案，只针对下面这一套组合：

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
| `skills/wrf-fsx-stack-deploy/` | 用 aws-hpc-builder 把编译器、MPI、依赖库和 WRF/WPS/WRFDA/OBSGRID 编到 FSx 上并验收 | 编译 wrapper 在 c8g.16xlarge + FSx 上实测 |
| `skills/wrf-pcluster-deploy/` | 按业务类型选队列，生成 ParallelCluster 配置，干跑校验，建集群，集群和 EFA 验收 | 配置生成和 `pcluster --dryrun` 已在宁夏验证；未实际建集群 |
| `skills/wrf-run/` | 准备公开数据，用 Slurm 跑 Matthew 和 CONUS 12 km，测速度和扩展性，比较精度 | Matthew 全流程在单节点（无 Slurm）实测；Slurm 和多节点未测 |
| `iam/` | InfraForge 部署机的最小权限角色：策略、生成和切换脚本 | `plan` 已在测试账号验证；`create`/`attach` 未实际运行 |
| `benchmarks/` | Hurricane Matthew 和 NCAR CONUS 12 km 的精度、速度对比结果和工具 | 已完成两轮 |
| `docs/hpc-builder.md` | 依赖的 aws-hpc-builder 版本，以及提给上游的改动 | — |

三个 skill 的顺序：集群部署 → 在集群上编译软件栈 → 跑算例。还没有集群时，可以先用独立编译机把栈编到 FSx 上。

## 依赖

编译引擎是 aws-hpc-builder（`hpc_build.sh`）的 fork，固定在某个 commit 上使用，见 `docs/hpc-builder.md`。
本项目不复制编译代码，只放 WRF 相关的部署、运行、验收和权限内容。
