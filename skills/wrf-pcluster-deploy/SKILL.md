---
name: wrf-pcluster-deploy
description: >-
  Plan, validate, create and accept an AWS ParallelCluster (Slurm) cluster for WRF on AWS
  Graviton4 (c8g) with Amazon Linux 2023 and an existing FSx for Lustre 2.15 file system
  mounted at /fsx, including AWS China regions. Picks queues from the user's workload
  (c8g.16xlarge without EFA, c8g.24xlarge or c8g.48xlarge with EFA), writes the cluster YAML,
  dry-runs it with the pcluster CLI, and checks every queue and the EFA path after creation.
  Use for WRF cluster deployment, ParallelCluster for WRF, 集群部署, WRF 集群, EFA queue
  design, or cluster acceptance. Not for x86 or AWS Batch.
license: MIT-0
compatibility: >-
  Needs AWS CLI v2, Python 3.9+ with pip for the pcluster CLI, credentials with the
  ParallelCluster user policies for the target account (aws or aws-cn partition), and an
  existing FSx for Lustre 2.15 file system in the cluster's VPC.
metadata:
  version: "1.3.0"
---

# WRF 集群部署：ParallelCluster + Graviton4 + FSx for Lustre

## 范围
- 只针对：Graviton4（c8g）、ParallelCluster 官方 AL2023 arm64 AMI、Slurm、已有的 FSx for Lustre 2.15 挂在 `/fsx`。
- 软件栈由 `wrf-fsx-stack-deploy` skill 编到 FSx 上；跑算例用 `wrf-run` skill。
- 头节点和计算节点都必须是 arm64（同一个 AMI）。

## 输入
缺少必填项时先问用户，不要猜：

| 项 | 必填 | 说明 |
|--|--|--|
| `AWS_PROFILE` / `AWS_REGION` | 是 | 中国区是 aws-cn 分区 |
| 业务类型 | 是 | 决定队列，见下表 |
| 每个队列的最大节点数 | 是 | 决定费用上限 |
| VPC、头节点子网、计算子网 | 是 | 计算子网必须和 FSx 同一个可用区 |
| FSx ID | 是 | 先用 `wrf-fsx-stack-deploy` 的 `fsx-precheck.sh` 检查 |
| FSx 客户端安全组 | 是 | 专用的 `wrf-fsx-client-sg`（`--fsx-client-sg`），不能是 VPC 默认安全组或 FSx 自己的安全组；没有时按 `wrf-fsx-stack-deploy/references/fsx.md` 新建（先问用户） |
| S3 前缀 | 是 | 放 `node-bootstrap.sh`；中国区还要放源码缓存和算例数据 |
| 允许 SSH 的来源 | 是 | `--allowed-ssh-cidr`：VPC CIDR、管理网段或前缀列表（`pl-...`；生成脚本用 AWS CLI 读出它的条目，需要 `ec2:GetManagedPrefixListEntries`，读不出来就拒绝）。不给时 ParallelCluster 会对 0.0.0.0/0 开放 22 端口，所以生成脚本要求必填；`0.0.0.0/0`、`::/0`（包括前缀列表里的）默认拒绝，用户明确要求时才加 `--allow-ssh-from-anywhere`（仍会打印警告） |
| 登录方式 | 否 | 默认只用 Session Manager；要 SSH 时再提供密钥对 |

### 业务类型和队列
| 业务类型 | 队列（`--queue`） | 机型 | EFA |
|--|--|--|--|
| 单节点作业、多个独立小作业（集合预报、小区域） | `small` | c8g.16xlarge（64 核） | 不支持 |
| 多节点大区域、高分辨率 | `large` | c8g.48xlarge（192 核），placement group | 开启 |
| 多节点，但单节点 96 核就够 | `large24` | c8g.24xlarge（96 核），placement group | 开启 |
| 自定义 | `NAME:TYPE[:efa][:max=N][:min=N]`，例如 `large:c8g.24xlarge:efa:max=2` | 任意 c8g 机型 | 写 `efa` 才开 |

- 预设名只决定默认机型：`small` 是 c8g.16xlarge，`large` 是 **c8g.48xlarge**，`large24` 是 c8g.24xlarge。想要名叫 `large` 的 c8g.24xlarge 队列，写 `large:c8g.24xlarge:efa:max=N`（字段里的机型覆盖预设）。
- 不写 `max=` 时每个队列最多 4 个节点。

用户只要 EFA 时，只能选 c8g.24xlarge 或 c8g.48xlarge；生成脚本会拒绝给 c8g.16xlarge 开 EFA。c8gn 在中国区库存很少，暂不使用。

## 必须先问用户
- 账号核对（`aws sts get-caller-identity`）。
- 创建集群前：列出头节点和各队列的机型、最大节点数，以及按需单价下的每小时费用上限，等用户确认。单价的依据和查询命令见 `references/cost.md`。
- 新建 IAM 角色或策略、新建或修改安全组、开放 22 端口。
- 删除集群：说明 FSx 不会随集群删除；删除 FSx 另外确认。

## 变量
非默认 PREFIX 时，下面这些要一起改；每条命令示例都带上 `PREFIX`。sbatch 默认把提交时 export 的变量带进作业。

| 变量 | 谁要设 | 默认值 | 用在哪 |
|--|--|--|--|
| `PREFIX` | 栈不在 `/fsx` 时，编译、验收、跑算例的每条命令 | `/fsx` | `build-wrf-stack.sh`、`build-on-compute.sbatch`、`cluster-acceptance.sh`、`run-case.sh`；生成配置时对应 `--stack-prefix` |
| `WRF_DATA` | 数据不放默认位置时，`stage-data.sh stage` 和跑算例 | `/fsx/wrf-data` | `stage-data.sh`、`run-case.sh` |
| `WORKDIR` | 不用默认作业目录时，提交算例前 | `/fsx/wrf-runs/<用户>/<算例>-<作业号>`（上级 `/fsx/wrf-runs` 要管理员先 `sudo install -d -m 1777 /fsx/wrf-runs`） | `matthew.sbatch`、`conus12km.sbatch` |
| `WRF_SKILL_SCRIPTS` | 在计算节点上编译时，提交前必须设 | 无，例如 `/fsx/src/wrf-skills/wrf-fsx-stack-deploy/scripts` | `build-on-compute.sbatch` |
| `WRF_RUN_SCRIPTS` | 跑算例时，提交前必须设 | 无，例如 `/fsx/src/wrf-skills/wrf-run/scripts` | `matthew.sbatch`、`conus12km.sbatch` |
| `HPC_SRC_S3` | 中国区编译时必须设 | 无（生成配置时 `--src-s3` 给同一个前缀） | `build-wrf-stack.sh` |
| `HPC_BUILDER_SHA256` | 从 skill 包解压的副本编译时必须设（git clone 不需要） | 无，`package-skills.sh` 打印的 `builder-sha256` | `build-wrf-stack.sh`、`build-on-compute.sbatch` |
| `AWS_REGION` | 本机的所有 AWS 命令；节点上用 `HPC_SRC_S3` 编译时 | 无 | `fsx-precheck.sh`、`ssm-run.sh`、`build-wrf-stack.sh`、`pcluster` |

## 执行方式
- 本地用 AWS CLI 和 pcluster CLI；节点上的命令用 SSM：`scripts/ssm-run.sh -i <实例 ID> [-u ec2-user] [-t 秒] <本地脚本> [参数...]` 把本地脚本经 `AWS-RunShellScript` 以指定用户（默认 ec2-user）运行，等它结束后打印状态、stdout 和 stderr。脚本不能超过 SSM 参数上限（约 97 KB），也不要在脚本或参数里放凭证（SSM 会保存命令参数）。SSM 最多返回 24000 字符的 stdout，长输出先写到实例上的文件，再用 `tail -n` 分段读。
- 集群创建约 10–20 分钟，不要阻塞：发起后汇报，用户问进度时再查 `pcluster describe-cluster`。
- 时间用北京时间。文件里只写占位符。

## Workflow

### 1. 凭证和 pcluster CLI
- 核对账号。操作者需要 ParallelCluster 的 pcluster 用户策略，见 `references/iam.md`。
- pcluster CLI 版本和 AMI 版本一致：
  ```bash
  python3 -m venv ~/pcluster-venv && ~/pcluster-venv/bin/pip install "aws-parallelcluster==<版本>"
  ~/pcluster-venv/bin/pcluster version
  ```
  版本用 `pcluster list-official-images --os alinux2023 --architecture arm64 --region $AWS_REGION` 能看到的最新版本。

### 2. 网络和 FSx
按 `references/networking.md` 检查：
- 头节点子网能访问互联网（公有子网 + IGW，或私有子网 + NAT）。
- 计算子网和 FSx 同一个可用区，有 NAT 或所需的 VPC 终端节点；读 S3 走 S3 网关终端节点。
- FSx 和节点各用专用安全组（`wrf-fsx-sg`、`wrf-fsx-client-sg`），见 `wrf-fsx-stack-deploy/references/fsx.md`。
- 下面的检查全部 PASS（FSx 用默认安全组、客户端组是默认安全组、规则不全、规则来源用了 CIDR 或前缀列表都会 FAIL）：
  ```bash
  FSX_ID=<fs-id> SUBNET_ID=<计算子网> AWS_REGION=$AWS_REGION [AWS_PROFILE=$AWS_PROFILE] \
    FSX_CLIENT_SG=<客户端安全组 sg-...> wrf-fsx-stack-deploy/scripts/fsx-precheck.sh
  ```

### 3. 上传节点初始化脚本
`wrf-fsx-stack-deploy/scripts/node-bootstrap.sh` 传到 `s3://<bucket>/<prefix>/node-bootstrap.sh`。它只装运行时用到的几个包，不更新系统；栈还没编时只给 WARN，不会让节点启动失败。
- 这个脚本在每个节点上以 root 运行，ParallelCluster 的 CustomActions 不能校验脚本内容，所以存放位置要管住（新建桶、改桶策略前先问用户）：
  - 只有管理员能写这个 S3 前缀（桶策略或 IAM 只给管理员 `s3:PutObject`），节点角色对它只读（生成的配置已经是 `EnableWriteAccess: false`）。
  - 桶开启版本控制（`aws s3api put-bucket-versioning --bucket <bucket> --versioning-configuration Status=Enabled`），被改写时能看出来并恢复。
  - 上传后记下对象的 sha256 和版本号，交付时写进汇报；之后核对：
    ```bash
    sha256sum node-bootstrap.sh
    aws s3 cp node-bootstrap.sh s3://<bucket>/<prefix>/node-bootstrap.sh
    aws s3api head-object --bucket <bucket> --key <prefix>/node-bootstrap.sh --query VersionId --output text
    aws s3 cp s3://<bucket>/<prefix>/node-bootstrap.sh - | sha256sum   # 与上面一致
    ```
- 它还把 systemd-logind 设为 `RemoveIPC=no`。默认的 `RemoveIPC=yes` 会在作业用户的登录会话结束时删掉该用户在 `/dev/shm` 下的共享内存。ParallelCluster 计算节点在作业开始时会开一个很短的 `su - <用户>` 会话，约 10 秒后结束；EFA 队列上 MPI 进程按需打开同节点其他进程的共享内存，被删后会一直重试，作业卡住不报错（实测 c8g.24xlarge 96 rank 跑 CONUS 12 km 时出现）。
- 改了 S3 上的脚本后，已经启动的节点不会重新执行；用 `scontrol update nodename=<节点> state=power_down_force` 让空闲节点重建。

### 4. 生成配置
```bash
scripts/make-cluster-config.py --region $AWS_REGION \
  --head-subnet <subnet> --compute-subnet <subnet, FSx 同 AZ> \
  --fsx-id <fs-id> --fsx-client-sg <sg-id> \
  --allowed-ssh-cidr <VPC CIDR 或管理网段> \
  --bootstrap-s3 s3://<bucket>/<prefix>/node-bootstrap.sh \
  --src-s3 s3://<bucket>/<src-prefix> --data-s3 s3://<bucket>/<data-prefix> \
  --skills-s3 s3://<bucket>/<prefix>/wrf-skills.tgz --stack-prefix "${PREFIX:-/fsx}" \
  --queue small:max=8 --queue large:max=4 > cluster.yaml
```
- `--skills-s3`：`scripts/package-skills.sh` 打出的 skill 包；只给头节点这一个对象的只读权限（第 7 步在头节点上下载）。
- 栈按 `HPC_OPT_PROFILE=fast` 编译时加 `--stack-unlimited`。
- 默认：根卷加密 gp3；所有节点只允许 IMDSv2（`Imds.ImdsSupport: v2.0`），头节点 IMDS 只对 root 和管理员开放；所有节点挂 `AmazonSSMManagedInstanceCore`；S3 只读到给定前缀；集群日志送 CloudWatch Logs，保留 180 天（`--log-retention-days`），删集群时保留；空闲 10 分钟缩容到 0。
- 所有参数按格式校验（子网、安全组、FSx ID、S3 URI、CIDR 等），格式不对直接退出，不会写出 YAML。
- 栈已经编好后再建集群时加 `--require-stack`：栈加载不了的节点启动失败，而不是只给 WARN。
- 审计：AWS API 操作由账号的 CloudTrail 记录；节点上的 bootstrap 输出和 Slurm 日志在上面的 CloudWatch 日志组里。

### 5. 干跑校验
```bash
pcluster create-cluster --cluster-name <name> --cluster-configuration cluster.yaml --dryrun true --region $AWS_REGION
```
返回 "Request would have succeeded" 才继续。不指定密钥对时有一条 KeyPairValidator WARNING，属于预期。

### 6. 创建集群（先问用户）
```bash
pcluster create-cluster --cluster-name <name> --cluster-configuration cluster.yaml --region $AWS_REGION
pcluster describe-cluster --cluster-name <name> --region $AWS_REGION --query clusterStatus
```
失败时用 `pcluster get-cluster-stack-events` 和头节点的 `/var/log/cfn-init.log`、`/var/log/parallelcluster/` 找第一处错误。

### 7. 把 skill 放到集群上，编译软件栈
本机打包，记下打印的两个值：包的 `sha256` 和 `builder-sha256`。skill 目录本身可以是符号链接（安装的 skill 指向 clone），skill 里面有任何符号链接就报错（打包不跟随链接，以免把外部文件带进包里）；macOS 上不带扩展属性。上传：
```bash
scripts/package-skills.sh -o wrf-skills.tgz --upload s3://<bucket>/<prefix>/wrf-skills.tgz
```
在头节点上（ec2-user；用 `ssm-run.sh` 执行时把下面写进一个本地脚本）：
```bash
aws s3 cp s3://<bucket>/<prefix>/wrf-skills.tgz /tmp/wrf-skills.tgz --region <region>
echo "<package-skills.sh 打印的 sha256>  /tmp/wrf-skills.tgz" | sha256sum -c -      # 不一致就停下
sudo install -d -o root -g root -m 0755 /fsx/src
sudo install -d -o "$(id -un)" -m 0755 /fsx/src/wrf-skills
tar -xzf /tmp/wrf-skills.tgz -C /fsx/src/wrf-skills --no-same-owner && chmod -R go-w /fsx/src/wrf-skills
```
- skill 副本放在 `/fsx/src/wrf-skills`，**不要放在 PREFIX 下**：PREFIX 和它的上级目录必须属于 root，否则编完验收失败（`build-wrf-stack.sh` 会在编译前拦下）。
- FSx 上还没有栈时，按 `wrf-fsx-stack-deploy` 第 3–5 步，在目标队列上编译：
  ```bash
  export PREFIX=/fsx WRF_SKILL_SCRIPTS=/fsx/src/wrf-skills/wrf-fsx-stack-deploy/scripts
  export HPC_SRC_S3=s3://<bucket>/<src-prefix> AWS_REGION=<region>   # 中国区
  export HPC_BUILDER_SHA256=<package-skills.sh 打印的 builder-sha256>   # 解压的副本必须设；不一致就拒绝编译
  sbatch --partition=<queue> $WRF_SKILL_SCRIPTS/build-on-compute.sbatch
  $WRF_SKILL_SCRIPTS/build-wrf-stack.sh status                          # 头节点上看进度
  ```

### 8. 集群验收
在头节点上以 ec2-user：
```bash
cd /fsx/src/wrf-skills/wrf-pcluster-deploy
PREFIX=/fsx scripts/cluster-acceptance.sh submit --efa-queue large    # 每个队列 1 个节点跑 wrf_verify.sh，EFA 队列 2 个节点
PREFIX=/fsx scripts/cluster-acceptance.sh report <submit 输出的结果目录>   # ${PREFIX}/log/acceptance-<时间>-<随机后缀>
```
- 每个队列的 `wrf_verify.sh` 要 `FAILURES=0`。
- EFA 队列强制走 OFI/EFA（`--mca pml cm --mca mtl ofi -x FI_PROVIDER=efa`）跑两节点 ping-pong，要有 `EFA_RUN_OK`；EFA 不通时这一步会失败，不会悄悄退回 TCP。
- `wrf_verify.sh` 还检查 `RemoveIPC=no`（EFA 节点上不满足即 FAIL），并用每核一个进程跑一次单节点通信测试。
- 验收会拉起节点，按实例计费到缩容为止。

## 交付和汇报
- 集群名、各队列机型和最大节点数、头节点登录方式（`aws ssm start-session` 或 SSH）。
- `node-bootstrap.sh` 和 skill 包在 S3 上的 sha256（和版本号）。
- 验收结果表（每个队列的 PASS/FAIL，EFA 延迟和带宽）。
- 仍在计费的资源：头节点一直计费；计算节点按使用计费；FSx 一直计费。
- 删除：`pcluster delete-cluster --cluster-name <name>`；FSx 是外部存储，不会被删除。

## 参考文件
- `references/networking.md`：子网、NAT 和终端节点、FSx 安全组、中国区
- `references/iam.md`：操作者权限和节点角色，`node-bootstrap.sh` 的存放要求
- `references/cost.md`：参考单价和按 AWS Price List API 查价
