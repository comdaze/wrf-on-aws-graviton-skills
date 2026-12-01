---
name: wrf-fsx-stack-deploy
description: >-
  Build and verify a shared WRF 4.6 stack (Arm compiler, Open MPI with EFA, HDF5, NetCDF,
  WRF, WPS, WRFDA, OBSGRID) on Amazon FSx for Lustre for AWS ParallelCluster clusters of
  AWS Graviton4 (c8g) nodes running Amazon Linux 2023, with the bundled build engine
  (hpc_build.sh), including AWS China regions. Every node only mounts FSx at /fsx and sources ${PREFIX}/scripts/env.sh (PREFIX a root-owned directory such as /fsx/wrf-stack/4.6.0).
  Use for WRF compilation or deployment on Graviton, WRF on FSx, hpc_build.sh, 存算分离, WRF 编译, WRF 部署, or acceptance checks of a WRF stack on a node.
  Not for x86, Amazon Linux 2, or stacks on local disks.
license: MIT-0
compatibility: >-
  Needs AWS CLI v2 with credentials for the target account (aws or aws-cn partition), an
  FSx for Lustre 2.15 file system, and a Graviton4 node with the ParallelCluster AL2023
  arm64 AMI where a sudo-capable regular user (ec2-user) runs the build.
metadata:
  version: "2.4.1"
  default-wrf-version: "4.6.0"
---

# WRF 共享软件栈：Graviton4 + ParallelCluster + FSx for Lustre

## 范围
- 只针对：Graviton4（c8g）、ParallelCluster 官方 AL2023 arm64 AMI、FSx for Lustre 2.15 挂在 `/fsx`。
- 编译引擎随 skill 提供，在 `builder/`（`hpc_build.sh`），说明和修改方法见 `builder/README.md`。
  它只有一条编译路径：aarch64 + Arm Compiler for Linux 的 GNU 编译器（`armgcc`）+ Open MPI；
  `-c`/`-i` 给其他值、或在非 aarch64 主机上运行都会直接报错退出。
- 编译器、MPI、依赖库和程序全部装在 `/fsx/aarch64/` 下，节点本地不装任何东西。
- 集群本身由 `wrf-pcluster-deploy` skill 负责；跑算例由 `wrf-run` skill 负责。

## 输入
缺少必填项时先问用户，不要猜：

| 变量 | 必填 | 说明 |
|--|--|--|
| `AWS_PROFILE` / `AWS_REGION` | 是 | 目标账号和区域；中国区是 aws-cn 分区 |
| FSx | 是 | 已有 FSx 的 ID，或者请用户确认新建（见 `references/fsx.md`） |
| 编译位置 | 是 | 独立编译机，或集群某个队列的计算节点（见第 3 步） |
| `HPC_SRC_S3` | 中国区必填 | 源码缓存的 S3 前缀 |
| `HPC_BUILDER_SHA256` | 是 | `package-skills.sh` 打包时打印的 `builder-sha256`；`build-wrf-stack.sh` 在编译前算出副本的值，不一致就拒绝（builder 以 sudo 权限运行） |
| `HPC_OPT_PROFILE` | 否 | 默认 `ieee`；`fast` 快约 3.5%，但作业必须 `ulimit -s unlimited` |
| `PREFIX` | 否 | 默认 `/fsx`。PREFIX 本身必须属于 root、不能被组或其他用户写，**不接受粘滞位**；往上每一级目录同样，但可以带粘滞位。`/fsx` 是 1777 时不要用 `PREFIX=/fsx`，改用专用目录，例如 `/fsx/wrf-stack/4.6.0`，见第 5 步 |

## 必须先问用户
- profile 和账号核对（`aws sts get-caller-identity`）。
- 新建 FSx、编译机或集群前：规格和持续费用。
- 新建 IAM 角色、改安全组、开放端口。
- 删除 FSx、实例或已有的软件栈：逐个确认 ID。
- `/fsx/aarch64/.world` 里已经有同版本 WRF：先问是验收、换 PREFIX 还是重建。

## 执行方式
- 本地只用 AWS CLI；实例上的命令用 `wrf-pcluster-deploy/scripts/ssm-run.sh -i <实例 ID> [-u ec2-user] <本地脚本>`（经 `AWS-RunShellScript`）或 `ssm start-session` 执行。SSM 输出会被截断，长输出写到文件后用 `tail -n` 分段读。
- 编译约 1 小时，必须后台运行；本地只查 `build-wrf-stack.sh status`，不要阻塞会话。
- 汇报时间用北京时间。文件里只写占位符，不写真实账号、bucket、资源 ID。

## Workflow

### 1. 确认凭证
`aws sts get-caller-identity --profile "$AWS_PROFILE"`，把账号和 ARN 给用户核对。

### 2. 准备 FSx
- 只读检查（`FSX_ID`、`SUBNET_ID`、`AWS_REGION` 必填，`AWS_PROFILE` 可选）：
  ```bash
  FSX_ID=<fs-id> SUBNET_ID=<节点子网> AWS_REGION=<region> [AWS_PROFILE=<profile>] \
    FSX_CLIENT_SG=<客户端安全组 sg-...> scripts/fsx-precheck.sh
  ```
  检查状态、Lustre 2.15、部署类型、与节点同 VPC/AZ、FSx 和客户端都用专用安全组（不是 VPC 默认安全组）、988 和 1018–1023 双向放通、
  规则来源只用安全组 ID（FSx 组的 Lustre 端口规则或客户端组的入站规则用了 CIDR 或前缀列表都判 FAIL）、没有对公网开放、剩余空间、是否已装同版本 WRF。
- 新建、复用、版本不匹配的处理见 `references/fsx.md`。新建必须显式指定 `FileSystemTypeVersion=2.15`。

### 3. 选编译位置
| 方式 | 适用 | 做法 |
|--|--|--|
| 集群计算节点（推荐） | 集群已建好 | 在目标队列上 `sbatch scripts/build-on-compute.sbatch`，编译机的 CPU 和运行节点一致 |
| 独立编译机 | 还没有集群 | c8g.16xlarge，ParallelCluster 的 AL2023 arm64 AMI，SSM 登录，安全组用 `wrf-fsx-client-sg`；`sudo scripts/node-bootstrap.sh --fsx-dns <dns> --mountname <name>` 挂载 FSx |

计算节点在私有子网时，需要 NAT 或 S3 网关终端节点才能访问 S3 源码缓存。

### 4. 准备 skill 和源码
- 把 skill 放到 FSx 上，例如 `/fsx/src/wrf-skills/wrf-fsx-stack-deploy`（含 `builder/`）：本机用 `wrf-pcluster-deploy/scripts/package-skills.sh --upload s3://<bucket>/<prefix>/wrf-skills.tgz` 打包上传，在节点上下载、核对 sha256 后解压（命令见 `wrf-pcluster-deploy` SKILL.md 第 7 步）。
- skill 副本**不要放在 PREFIX 下**，也不要为了放它而以普通用户先建 PREFIX：PREFIX 必须属于 root（见第 5 步）。副本所在目录和往上每一级只能属于 root 或编译用户（可写的目录必须带粘滞位），副本里不能有符号链接、组或其他用户可写的文件，也不能有其他用户的文件，否则 `build-wrf-stack.sh` 在编译前报错。
- 中国区：在海外机器上运行 `builder/scripts/fetch_sources.sh --with-compiler --upload`（`S3_URI=s3://<bucket>/<prefix>`）准备源码缓存。
- 每个源码包解压前按 `builder/modules/sources.lock` 校验 SHA256；没有登记的包（例如改了版本）会直接报错。确需使用时，把该包的文件名写进 `HPC_UNPINNED_SOURCES`（空格分隔，只对列出的包放行），并告诉用户。
- 编译节点的实例角色只需要该前缀的 `s3:GetObject`（按 `sources.lock` 逐个下载，不需要 `s3:ListBucket`；ParallelCluster 的 `S3Access` 就是这样授权的）。

### 5. 编译
以 ec2-user 运行（不能用 root：ACfL 安装器用 root 会注册 RPM，覆盖其他安装）：
```bash
export PREFIX=/fsx                                               # 默认值；非默认时每条命令都要带上
export HPC_SRC_S3=s3://<bucket>/<prefix> AWS_REGION=<region>   # 中国区
export HPC_BUILDER_SHA256=<builder-sha256>                       # 必填：package-skills.sh 打印的值
scripts/build-wrf-stack.sh start      # 后台：wrf → wps → wrfda → obsgrid，然后自动验收
scripts/build-wrf-stack.sh status     # 阶段、是否在运行、最近日志
```
- 编译前检查 PREFIX：已存在时，PREFIX 本身必须属于 root、不能被组或其他用户写（**PREFIX 本身没有粘滞位例外**，1777 的 `/fsx` 不能直接当 PREFIX，改用 `/fsx/wrf-stack/4.6.0` 这样的专用目录）；往上每一级必须属于 root、不能被组或其他用户写（粘滞位目录除外）。不合格就报错并给出修正命令（`sudo chown root:root <目录> && sudo chmod go-w,a-t <目录>`）；不存在时用 `sudo install -d -o root -g root -m 0755` 创建。
- 同时检查构建会写的、已经存在的路径（不检查 PREFIX 下与构建无关的目录，例如 `src`、`wrf-runs`、数据目录）：`scripts`、`src-cache` 的本身和整个子树必须属于 root、不能被组或其他用户写；`aarch64` 的整个子树必须属于 root 或当前用户（库由 root 安装，WRF、WPS、WRFDA、OBSGRID 以编译用户的身份编译）、不能被组或其他用户写；都不跟随符号链接，链接本身的属主也按同样规则检查，第一个不合格的条目会在报错里列出。`log`、`spooler` 必须属于 root 或当前用户、不能被组或其他用户写、不是符号链接。原因：编译以 sudo 写这些路径，`verify` 和 `run-case.sh` 会执行或 source 其中的脚本。验收要求每个库到 `/` 的路径都只有 root 能改，PREFIX 不符合时编完也过不了验收。
- `status` 在头节点上也能看 sbatch 在计算节点上的编译：PID 文件记录"主机名 PID 作业号"，不同主机时按 `squeue` 的作业状态显示；无法确认时显示 `on <主机> (cannot confirm from here)`，这时 `start`/`run` 不会再启动一次编译（节点已经不在时删掉 `${PREFIX}/log/wrf-stack-build.pid`）。
- 编译目录默认在节点本地 `/var/tmp/wrf-stack-build-<用户>`（`HPC_BUILD_WORKDIR`，权限 0700；已存在时必须属于当前用户且不是符号链接），只有安装目录在 FSx 上；在 FSx 上编译慢约 3 倍。
- `${PREFIX}/log` 和 `${PREFIX}/spooler` 属于编译栈的用户（权限 0755），验收也用这个用户跑。
- 实测耗时（c8g.16xlarge）：编译器、Open MPI、依赖库和 WRF 约 28–40 分钟，WPS 1 分钟，WRFDA 约 12 分钟，OBSGRID 约 20 秒。
- 任何模块失败，`hpc_build.sh` 都以非 0 退出，stage 为 `failed-<模块>`；按 `status` 打印的日志找第一处错误，修复后重新 `start`，已完成的模块会跳过。常见问题见 `references/troubleshooting.md`。
- `${PREFIX}/log` 里的编译和验收日志所有用户可读（不含凭证）；站点要求不可读时的做法见 `references/troubleshooting.md`。

### 6. 验收
- 在每个队列的一个计算节点上运行 `scripts/build-wrf-stack.sh verify`（即 `${PREFIX}/scripts/wrf_verify.sh`）。它以有 sudo 权限的用户执行该脚本，所以先做 PREFIX 链检查，要求 `${PREFIX}/scripts` 里的每个文件属于 root、不能被组或其他用户写，并对 `aarch64` 等构建路径做和编译前相同的检查（脚本会运行其中的程序），不合格就拒绝执行（`verify` 不创建任何东西）。
- 检查：编译器和 MPI 来自 FSx、MPI wrapper 调用的是栈内编译器、Open MPI 带 OFI（EFA）、两 rank MPI、NetCDF classic 和 NetCDF-4 读写、所有程序 ldd 和 RPATH 不出 PREFIX、编译 CPU 与当前节点兼容。
- 自动验收失败时 stage 为 `verify-failed`。修正原因（例如 PREFIX 的属主和权限）后**只需重跑** `scripts/build-wrf-stack.sh verify`，不用重编；通过后 stage 自动改为 `done`（只对不带额外参数的 `verify`；带参数如 `verify --smoke <目录>` 照常转发但不改 stage）。
- "libraries outside PREFIX and the OS image" 和 "library paths that non-root users can change" 是两种不同的 FAIL：前者是库的来源不对，后者是路径的属主或权限不对（见 `references/troubleshooting.md`）。
- `--smoke <算例目录>` 只接受当前用户或 root 控制的目录（规则同 `wrf-run` 的数据检查），目录里出现任何符号链接都会拒绝。
- `FAILURES=0` 只说明环境正确；算例用 `wrf-run` skill 的 Matthew 公开算例补测，没跑的项目如实报 NOT_VERIFIED。

## 交付和汇报
- 用户使用方式：`source ${PREFIX}/scripts/env.sh 0 0`，WRF 在 `${PREFIX}/aarch64/armgcc/openmpi/WRF-4.6.0`，WPS 在其下 `WPS-4.6.0`，WRFDA 在 `${PREFIX}/aarch64/armgcc/openmpi/WRFDA-4.6.0`（例如 `PREFIX=/fsx/wrf-stack/4.6.0`）。
- 汇报：`builder-sha256` 和 skill 版本（编译日志第一行）、编译选项（`HPC_CPU_TARGET`、`HPC_OPT_PROFILE`）、验收报告路径和 PASS/FAIL、仍在计费的资源。

## 参考文件
- `references/sizing.md`：机型、EFA、FSx、编译选项
- `references/fsx.md`：FSx 新建、复用、版本不匹配，安全组，挂载
- `references/troubleshooting.md`：编译和运行的常见问题、中国区下载
- `references/install.md`：在 Kiro、Claude Code、Codex 中安装本 skill
