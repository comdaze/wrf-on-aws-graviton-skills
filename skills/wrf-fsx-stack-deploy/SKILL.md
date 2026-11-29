---
name: wrf-fsx-stack-deploy
description: >-
  Deploy a compute/storage-separated WRF stack on AWS Graviton (c8g) with Amazon
  Linux 2023 and FSx for Lustre 2.15, including AWS China regions. Builds the Arm
  compiler, Open MPI, HDF5/NetCDF and WRF/WPS/WRFDA/OBSGRID directly into
  /fsx/wrf-stack/<version>, so a new node only mounts FSx and sources env.sh.
  Also covers acceptance checks on new nodes and FSx Lustre version mismatch.
  Use when the user mentions WRF deployment or compilation, aws-hpc-builder,
  WRF on Graviton, WRF on FSx, ParallelCluster WRF, numerical weather prediction
  HPC clusters, 存算分离, WRF 部署, WRF 编译, or FSx for Lustre mount failures.
license: MIT-0
compatibility: >-
  Requires bash, AWS CLI v2 with credentials for the target account (aws or
  aws-cn partition) and the Session Manager plugin. Target nodes use the AWS
  ParallelCluster official AL2023 arm64 AMI on Graviton instances.
metadata:
  author: example-org
  version: "1.2.0"
  default-wrf-version: "4.6.0"
---

# WRF 存算分离部署（Graviton + FSx for Lustre）

## Overview
整套软件栈只装在 FSx for Lustre 的 `/fsx/wrf-stack/${WRF_VERSION}` 下，节点本地不装任何东西：
- Arm 编译器（默认 ACfL 24.04 附带的 Arm GNU 13.2）
- Open MPI 4.1.8 和全部依赖库
- WRF、WPS、WRFDA、OBSGRID

做法是**先建 FSx 并挂载到 `/fsx`，再直接在 FSx 上编译**。编译时写入的 RPATH、`.la` 文件和 MPI wrapper 都是绝对路径，所以一开始就要用最终路径。之后任何同构节点只需挂载 FSx，再 `source env.sh` 就能运行。

## 输入
开始前收集以下值，缺少必填项时先问用户，不要猜：

| 变量 | 必填 | 说明 |
|--|--|--|
| `AWS_PROFILE` | 是 | 目标账号的 CLI profile。中国区属于 aws-cn 分区，不支持 `aws login` |
| `AWS_REGION` | 否 | 默认 `cn-northwest-1`；北京是 `cn-north-1` |
| `SUBNET_ID` | 是 | FSx 和所有节点所在子网，要求同 VPC、同 AZ |
| `FSX_ID` | 否 | 复用已有 FSx 时填写；留空则新建 |
| `WRF_VERSION` | 否 | 默认 `4.6.0`，写完整三段 |
| `S3_SRC_URI` | 否 | 源码和编译器包的 S3 缓存位置，例如 `s3://my-bucket/wrf-stack/src` |

## 先判断走哪条路径
| 用户意图 | 执行步骤 |
|--|--|
| 全新部署 | 1 → 7 |
| 复用已有 FSx 部署 | 1、2，第 3 步走复用预检，再 4 → 7 |
| 只验收新节点（FSx 已挂载、栈已存在） | 2 → 7，不重建、不重编 |
| FSx 挂载失败或 Lustre 版本不匹配 | 2 → 第 3 步的版本不匹配分支 |

## 必须停下来问用户的情况
- 选择 profile 和账号，以及 `sts get-caller-identity` 的结果核对
- 创建 FSx 或启动 EC2 之前：说明规格和持续费用
- 新建 IAM 角色、安全组，或开放端口
- 删除任何 FSx 或实例：逐个确认 ID，并列出不能动的资源
- 目标目录 `/fsx/wrf-stack/${WRF_VERSION}` 已存在
- 编译器选择：默认 GCC 13.2，ATfL 仅作评测
- 验收后编译机、本地备份和 FSx 是否保留

## 执行方式
- 本地只用 AWS CLI。实例上的命令通过 `aws ssm send-command` 执行，或用 `aws ssm start-session` 交互。
- SSM 返回的输出可能被截断，要用 `tail -n` 分段读日志，并核对行数。
- 长任务（下载、编译）在实例上用 `nohup` 或 `setsid` 后台运行。本地只轮询 `build-stage` 状态文件和日志，不要阻塞会话。
- 汇报时间一律用北京时间（UTC+8）。
- 如果你所在的环境不能直接执行命令（例如 AWS Quick 这类对话助手），就把每一步的命令交给本机的编码 agent（Kiro、Claude Code、Codex 等）执行。耗时长的任务用非阻塞方式下发，由你负责确认和汇报；上面列出的必须询问用户的情况，同样要先问用户再继续。

## Workflow

### 1. 选型
确定实例规格、FSx 配置和编译器，由用户确认。细节见 `references/sizing.md`。

### 2. 确认凭证
运行 `aws sts get-caller-identity --profile "$AWS_PROFILE"`，把账号和 ARN 给用户核对。凭证过期时请用户刷新。

### 3. 准备 FSx
- 运行 `scripts/fsx-precheck.sh`（只读），检查状态、Lustre 版本、VPC/AZ、安全组端口、容量，以及目标目录是否已存在。
- 新建时必须显式指定 `FileSystemTypeVersion=2.15`。PCluster AMI 的客户端是 2.15.x，连不上默认的 2.10。
- 新建、复用、版本不匹配三个分支的处理见 `references/fsx.md`。

### 4. 启动编译机并挂载 FSx
- 实例：ParallelCluster 官方 AL2023 arm64 AMI，c8g.16xlarge，放在 `$SUBNET_ID`，加密 gp3 根卷，强制 IMDSv2，通过 SSM 登录，不对公网开放 22 端口。
- 用 `scripts/node-bootstrap.sh` 挂载并写入 fstab（`_netdev`）。需要先设置 `FSX_DNS` 和 `FSX_MOUNTNAME`。
- 验证：`findmnt -t lustre /fsx` 有输出。

### 5. 缓存源码和编译器
- `scripts/versions.lock` 的 `SOURCE_ARCHIVES` 列出每个源码包的文件名、SHA256 和上游下载地址，编译器地址是 `ARM_COMPILER_URL`。
- 中国区直连 GitHub 或 Arm 官网很慢（20–60 KB/s）。在海外区域的 EC2 或本机运行：
  ```bash
  S3_SRC_URI=s3://my-bucket/wrf-stack/src AWS_PROFILE=<目标账号 profile> AWS_REGION=$AWS_REGION \
    scripts/fetch-sources.sh --with-compiler --upload
  ```
  脚本逐个校验 SHA256，`FAILURES=0` 才算完成。S3 里已有同样大小的对象会跳过。
- `scripts/build.sh` 按 `ARM_ARCHIVE`（仅编译器）→ `SRC_CACHE=/fsx/wrf-stack/src-cache` → `S3_SRC_URI` → `ARM_ARCHIVE_URL` / `SRC_URL_BASE` → 上游地址的顺序找包。上游下载低于 `MIN_DOWNLOAD_BPS`（默认 50 KB/s）持续 60 秒就放弃，并提示改用 S3 缓存。设置 `UPSTREAM_FETCH=0` 可完全禁止直连上游。

### 6. 在 FSx 上后台并行编译
- 入口：`scripts/control-build.sh`，以 ec2-user 在编译机上后台运行：
  ```bash
  sudo mkdir -p /fsx/wrf-stack /fsx/aarch64 && sudo chown ec2-user /fsx/wrf-stack /fsx/aarch64
  S3_SRC_URI=s3://my-bucket/wrf-stack/src nohup setsid scripts/control-build.sh > /dev/null 2>&1 &
  ```
  实例角色需要该 S3 前缀的读权限。没有权限时，先把文件放进 `SRC_CACHE`，或给编译器包设置 `ARM_ARCHIVE_URL`（预签名 URL）。
- 脚本开头检查 `/fsx` 是否为 Lustre、`PREFIX` 是否在 `/fsx` 下，并用锁保证同一 `PREFIX` 只有一个总控在跑。
- 顺序：
  1. 校验全部源码包，缺包几分钟内就报错退出。
  2. 安装编译器并复制到 `PREFIX`。
  3. 编依赖库：zlib、libpng、JasPer、Open MPI（`--without-libfabric`）、HDF5、PnetCDF、NetCDF。
  4. WRF、WRFDA、OBSGRID 并行编译。
  5. WRF 成功后编 WPS。
- 并发数按 CPU 和内存自动计算，可用 `JOBS_TOTAL`、`WRF_JOBS`、`WRFDA_JOBS` 覆盖。
- 进度：`cat $PREFIX/build-stage`；总日志 `$PREFIX/logs/control-build.log`；各阶段日志 `$PREFIX/logs/<sources|deps|wrf|wrfda|obsgrid|wps>-driver.log`。
- 完成标志：`build-stage` 为 `component-builds-complete`，并生成 9 个程序，分别是 wrf.exe、real.exe、geogrid.exe、ungrib.exe、metgrid.exe、da_wrfvar.exe、da_update_bc.exe、obsproc.exe、obsgrid.exe。
- 出错时读对应组件的日志，做最小修复后重新运行 `control-build.sh`。已验证通过的组件会自动跳过，不用手动挑组件。常见问题见 `references/troubleshooting.md`。

### 7. 新节点验收
- 在另一台只挂载 FSx 的新实例上，以 ec2-user 运行 `scripts/verify.sh`。
- 脚本在 `env -i` 的干净 shell 里只 `source env.sh`，检查以下各项：
  - 9 个程序的 ldd 结果
  - 不引用 `$HOME`、`/opt/arm`、`/opt/amazon/openmpi`
  - `mpirun -np 2` 能跑通
  - NetCDF 写入后读回数值一致
- 有客户小算例时，加 `--smoke <case_dir>` 实际跑一次 real.exe 和 wrf.exe。
- `FAILURES=0` 只说明环境正确。没有算例的项目会标为 NOT_VERIFIED，要如实告诉用户。

## 交付和汇报
- 交付物在 `/fsx/wrf-stack/${WRF_VERSION}/` 下：`env.sh`、`node-bootstrap.sh`、`README.md`、`versions.lock`、`logs/`
- 汇报内容：
  - FSx 挂载命令
  - `fsx-precheck.sh` 和 `verify.sh` 的结果表
  - 仍在计费的资源
- 文件中只写占位符，不写真实账号、bucket、资源 ID 或个人 alias。

## 参考文件
- `references/sizing.md`：实例、FSx、编译器选型
- `references/fsx.md`：新建、复用和版本不匹配的处理，安全组，挂载
- `references/troubleshooting.md`：常见编译和挂载错误，中国区下载
- `references/install.md`：在 Kiro、Claude Code、Codex 等工具中安装本 skill
