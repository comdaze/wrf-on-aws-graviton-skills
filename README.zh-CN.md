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
| `skills/wrf-run/` | 准备公开数据，用 Slurm 跑 Matthew 和 CONUS 12 km，测速度和扩展性，比较精度 | 经 Slurm 实测：Matthew（`small`）；CONUS 12 km（3 次中位数）在 `small` 1 节点 0.488 s/步，`large` 1 节点 0.387 s/步、2 节点 0.201 s/步 |
| `docs/benchmarks.md` | 实测结果：编译选项的速度和精度对比、多节点扩展 | — |
三个 skill 的顺序：集群部署 → 在集群上编译软件栈 → 跑算例。还没有集群时，可以先用独立编译机把栈编到 FSx 上。

skill 采用 Agent Skills 格式（`SKILL.md` 加 `scripts/`、`references/`），可在 Kiro、Claude Code、Codex 中使用，
安装方法见 `skills/wrf-fsx-stack-deploy/references/install.md`。

## 测试范围

已在宁夏区端到端实测（ParallelCluster 3.16、Amazon Linux 2023、FSx for Lustre 2.15、S3 源码缓存）：用生成的配置建集群，
在计算节点上完整编译软件栈，c8g.16xlarge 队列和 c8g.24xlarge EFA 队列验收，Hurricane Matthew，CONUS 12 km 1 节点和 2 节点。

还没有覆盖：
- 全球区域，以及直接从上游网站下载源码（所有编译都走了 S3 源码缓存）；按 commit 检出 Noah-MP 只在用 tag 源码包编译时才会用到。
- 新建 FSx（测试复用了已有的 FSx）、c8g.48xlarge 的 `large` 预设、使用专用客户端安全组的独立编译机、
  `fast` 编译选项配合 `--stack-unlimited`、`stage-data.sh fetch` 从 NCAR 下载。
- WRFDA 和 OBSGRID 的公开数据算例（`wrf_verify.sh` 报 NOT_VERIFIED）。

## 安全相关的默认行为

- builder 只有一条编译路径：aarch64（Graviton）+ Arm Compiler for Linux（`armgcc`）+ Open MPI。其他编译器和 MPI
  连同它们不校验的下载一起删掉了；`hpc_build.sh` 拒绝其他 `-c`/`-i` 值，并在执行任何命令前校验 `-p`、`-M` 和会进入 root 命令的环境变量。
- 每个源码包解压前按 `builder/modules/sources.lock` 校验 SHA256；没有登记的包直接报错，只有把确切文件名写进
  `HPC_UNPINNED_SOURCES` 才放行。
- 下载校验 TLS 证书；Noah-MP 按 WRF 发布版本固定的 commit 检出。
- 生成的集群只允许 `--allowed-ssh-cidr`（必填）给出的网段或前缀列表访问 SSH（`0.0.0.0/0`、`::/0` 默认拒绝，前缀列表会用 AWS CLI 读出条目
  同样检查，加 `--allow-ssh-from-anywhere` 才接受），只用 IMDSv2，日志送 CloudWatch Logs。`node-bootstrap.sh` 在每个节点上以 root 运行，
  它所在的 S3 对象只能由管理员写（见 `wrf-pcluster-deploy/references/iam.md`）。
- FSx 和客户端各用专用安全组（不用 VPC 默认安全组），规则来源只用安全组 ID，不用 CIDR 或前缀列表，否则 `fsx-precheck.sh` 判 FAIL。
  独立节点以 `nosuid,nodev` 挂载 `/fsx`；集群节点由 `node-bootstrap.sh` 在本次开机内重新挂载。
- 节点设置 systemd-logind `RemoveIPC=no`，MPI 共享内存不会因登出被删（否则 EFA 作业可能卡住）。
- 编译、运行和数据目录必须属于使用它的用户，且所在路径不能被其他用户改动。栈的 PREFIX 本身必须属于 root 且不能被组或其他用户写（没有粘滞位例外，1777 的 `/fsx` 请改用 `/fsx/wrf-stack/4.6.0` 这样的专用目录），往上每一级同样（可带粘滞位）；其下已有的构建路径（`scripts`、`aarch64`、`src-cache`、`log`、`spooler`）在编译前检查，`verify` 拒绝执行不安全的 `wrf_verify.sh`；会被读取或复制的目录树（skill 副本、算例数据、smoke 算例）不能有符号链接；
  skill 副本（例如 `/fsx/src/wrf-skills`，放在 PREFIX 之外）只能属于 root 或编译用户；副本不是 git clone 时，编译还要求
  `HPC_BUILDER_SHA256`（`package-skills.sh` 打印的 builder 摘要），不一致就拒绝；`package-skills.sh` 拒绝 skill 里的符号链接，外部文件不会被打进包；算例数据必须带 `stage-data.sh` 的标记，
  属于跑算例的用户或 root。

## 许可证

MIT-0，见 [LICENSE](LICENSE)。

## 致谢

`skills/wrf-fsx-stack-deploy/builder/` 中的编译引擎源自
[aws-hpc-builder](https://github.com/aws-samples/aws-hpc-builder)（MIT-0，许可证保留在 `builder/LICENSE`）。
