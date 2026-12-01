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

skill 采用 Agent Skills 格式（`SKILL.md` 加 `scripts/`、`references/`），可在 Kiro、Claude Code、Codex 中使用。
skill 正文和参考文档是中文，提示词用中文或英文都可以。

## 安装 skill

三个 skill 装在运行 AI agent 的机器上（自己的笔记本或一台管理机），不用装到集群上。集群建好后，
`wrf-pcluster-deploy` 会把 skill 打包，放到 FSx 的 `/fsx/src/wrf-skills` 给节点使用。

这台机器需要：
- 支持 Agent Skills 的 agent：Kiro（IDE 或 CLI）、Claude Code 或 Codex CLI；
- AWS CLI v2，以及目标账号的凭证（中国区是 `aws-cn` 分区），所需权限见 `skills/wrf-pcluster-deploy/references/iam.md`；
- Python 3.9 或更新版本（skill 会把 `pcluster` CLI 装进虚拟环境），以及 git。

克隆仓库，把三个 skill 链接到你所用 agent 的 skill 目录：

| Agent | skill 目录（所有项目） | 只对一个项目 |
|--|--|--|
| Kiro（IDE 和 CLI） | `~/.kiro/skills/` | `.kiro/skills/` |
| Claude Code | `~/.claude/skills/` | `.claude/skills/` |
| Codex CLI | `~/.codex/skills/` | 见 `skills/wrf-fsx-stack-deploy/references/install.md` |

```bash
git clone git@github.com:comdaze/wrf-on-aws-graviton-skills.git ~/wrf-on-aws-graviton-skills
SKILLS_HOME=~/.kiro/skills      # Claude Code 用 ~/.claude/skills，Codex CLI 用 ~/.codex/skills
mkdir -p "$SKILLS_HOME"
for s in wrf-pcluster-deploy wrf-fsx-stack-deploy wrf-run; do
  ln -sfn ~/wrf-on-aws-graviton-skills/skills/$s "$SKILLS_HOME/$s"
done
```

用链接安装，之后在 `~/wrf-on-aws-graviton-skills` 里 `git pull` 就能更新 skill。

- 三个 skill 要一起装，目录名保持不变（`wrf-pcluster-deploy`、`wrf-fsx-stack-deploy`、`wrf-run`）：它们互相引用，
  `package-skills.sh` 也要在同级目录里找另外两个。
- 格式校验：`uvx --from skills-ref agentskills validate ~/wrf-on-aws-graviton-skills/skills/wrf-run`（另外两个同样）。
- 装好后新开一个 agent 会话。agent 会按你的问题自动选用 skill；在 Kiro 和 Claude Code 里也可以直接调用，例如 `/wrf-pcluster-deploy`。

## 使用方法

### 开始前准备

准备好下面这些，缺什么 agent 会问：
- AWS profile 和区域。
- 一个 FSx for Lustre 2.15（或者同意新建），以及它所在的 VPC：一个头节点子网，一个和 FSx 同可用区的计算子网。
- 一个 S3 桶和前缀，放 `node-bootstrap.sh` 和 skill 包。中国区还要放源码缓存和算例数据：在能快速访问上游网站的机器上（例如海外区域的实例）
  下载一次再传到 S3，agent 会在那台机器上运行 `fetch_sources.sh --upload` 和 `stage-data.sh fetch --upload`。
- 业务类型（单节点还是多节点作业、最多多少个节点），以及允许访问头节点 SSH 的网段。

凡是会花钱的操作，agent 都会先停下来问你（先列出机型、节点上限和每小时费用上限）；改 IAM 或安全组、删除任何东西之前也会先问。
在 c8g.16xlarge 上编一次软件栈约 75 分钟，agent 放在后台跑，你问进度时它再汇报。

### 提示词示例

把 `<...>` 换成你自己的值。

端到端：
```text
用 wrf-pcluster-deploy、wrf-fsx-stack-deploy、wrf-run 这三个 skill，在宁夏区（cn-northwest-1，profile <profile>）
部署跑 WRF 4.6 的 Graviton4 集群：复用 VPC <vpc-id> 里的 FSx <fs-id>；业务是多节点区域预报，最多 4 个带 EFA 的
c8g.24xlarge 节点；S3 前缀 s3://<bucket>/wrf；SSH 只允许 10.0.0.0/16。集群建好后在计算节点上把软件栈编到
/fsx/wrf-stack/4.6.0，做集群和 EFA 验收，再跑 Hurricane Matthew。每一步花钱的操作先问我。
```

分步：

| 步骤 | 提示词 |
|--|--|
| 检查 FSx | `检查 FSx <fs-id> 能不能从子网 <subnet-id> 用客户端安全组 <sg-id> 给 c8g 集群挂载。` |
| 规划集群 | `为 WRF 集合预报规划一个 ParallelCluster 集群：单节点作业，同时最多 8 个。生成配置并干跑，列出每小时费用上限，等我确认再创建。` |
| 中国区源码和数据 | `准备中国区用的源码缓存和 Matthew 算例数据，分别上传到 s3://<bucket>/hpc-src 和 s3://<bucket>/wrf-data。`（在中国区以外的机器上） |
| 编译软件栈 | `在集群 <cluster-name> 的 small 队列上把 WRF 4.6 软件栈编到 /fsx/wrf-stack/4.6.0，源码用 s3://<bucket>/hpc-src，编完验收。` |
| 看进度 | `软件栈编到哪一步了？` 或 `验收失败了，帮我查原因。` |
| 功能验证 | `在 small 队列上用 Hurricane Matthew 验证集群。` |
| 性能测试 | `在 large 队列上跑 CONUS 12 km 的 1、2、4 节点，给出每步耗时和扩展效率。` |
| 自己的算例 | `用 s3://<bucket>/case1/ 里的 namelist.wps 和 namelist.input 写一个 sbatch 脚本，在 large 队列的 2 个节点上跑。` |
| 清理 | `删除集群 <cluster-name>，FSx 保留。` |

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
  skill 副本（例如 `/fsx/src/wrf-skills`，放在 PREFIX 之外）只能属于 root 或编译用户；编译还要求
  `HPC_BUILDER_SHA256`（`package-skills.sh` 打印的 builder 摘要，git clone 也一样），不一致就拒绝；`package-skills.sh` 拒绝 skill 里的符号链接，外部文件不会被打进包；算例数据必须带 `stage-data.sh` 的标记，
  属于跑算例的用户或 root。

## 许可证

MIT-0，见 [LICENSE](LICENSE)。

## 致谢

`skills/wrf-fsx-stack-deploy/builder/` 中的编译引擎源自
[aws-hpc-builder](https://github.com/aws-samples/aws-hpc-builder)（MIT-0，许可证保留在 `builder/LICENSE`）。
