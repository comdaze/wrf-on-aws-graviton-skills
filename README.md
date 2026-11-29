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
| `skills/wrf-fsx-stack-deploy/` | 把编译器、MPI、依赖库和 WRF/WPS/WRFDA/OBSGRID 编到 FSx 上并验收；编译引擎在其 `builder/` 下 | 在 c8g.16xlarge + FSx 和集群计算节点上实测 |
| `skills/wrf-pcluster-deploy/` | 按业务类型选队列，生成 ParallelCluster 配置，干跑校验，建集群，集群和 EFA 验收 | 已在宁夏实际建集群，`small`（c8g.16xlarge）和 `large`（c8g.24xlarge + EFA）队列验收全部通过 |
| `skills/wrf-run/` | 准备公开数据，用 Slurm 跑 Matthew 和 CONUS 12 km，测速度和扩展性，比较精度 | 经 Slurm 实测：Matthew（`small`）；CONUS 12 km 在 `small` 1 节点 0.499 s/步，`large` 1 节点 0.387 s/步、2 节点 0.260 s/步 |
| `iam/` | InfraForge 部署机的最小权限角色：策略、生成和切换脚本 | `plan` 已在测试账号验证；`create`/`attach` 未实际运行 |
| `benchmarks/` | Hurricane Matthew 和 NCAR CONUS 12 km 的精度、速度对比结果和工具 | 已完成两轮 |
| `docs/hpc-builder.md` | 内置编译引擎与 aws-hpc-builder 的关系，以及提给上游的改动 | — |
| `tools/sync-builder.sh` | 从 aws-hpc-builder 检出目录刷新 `builder/` | — |

三个 skill 的顺序：集群部署 → 在集群上编译软件栈 → 跑算例。还没有集群时，可以先用独立编译机把栈编到 FSx 上。

## 依赖

本项目独立运行，不需要另外下载 aws-hpc-builder。编译引擎是 aws-hpc-builder（`hpc_build.sh`）中 WRF 栈用到的
部分，放在 `skills/wrf-fsx-stack-deploy/builder/`，与来源逐字节相同；来源 commit 见其中的 `SOURCE`，
与上游的关系见 `docs/hpc-builder.md`。
