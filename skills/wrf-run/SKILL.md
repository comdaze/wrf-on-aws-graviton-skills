---
name: wrf-run
description: >-
  Run and validate WRF 4.6 workloads on an AWS ParallelCluster cluster of AWS Graviton4
  (c8g) nodes whose WRF stack is shared from FSx for Lustre at /fsx, including AWS China
  regions. Stages public NCAR data (Hurricane Matthew tutorial case, WPS static data, CONUS
  12 km benchmark), runs WPS, real.exe and wrf.exe through Slurm, measures time per step
  and node scaling, and compares outputs against reference runs. Use for WRF 运行, WRF 算例,
  WRF benchmark, WRF scaling on Graviton, validating a WRF cluster with public data, or
  writing sbatch scripts for WRF on ParallelCluster. Not for building the stack.
license: MIT-0
compatibility: >-
  Needs a ParallelCluster cluster with Slurm and the WRF stack built under /fsx by the
  wrf-fsx-stack-deploy skill, plus S3 read access on the nodes for staged data in
  China regions.
metadata:
  version: "1.2.0"
---

# WRF 运行和验证：ParallelCluster + Graviton4 + FSx for Lustre

## 范围
- 前提：集群已建好（`wrf-pcluster-deploy`），软件栈在 `/fsx` 下且 `wrf_verify.sh` 通过（`wrf-fsx-stack-deploy`）。
- 验证用公开数据；客户自己的算例按"客户算例"一节改写。

## 变量
栈不在 `/fsx` 时，下面这些要一起改；命令示例都带上 `PREFIX`。sbatch 默认把提交时 export 的变量带进作业。

| 变量 | 谁要设 | 默认值 | 用在哪 |
|--|--|--|--|
| `PREFIX` | 栈不在 `/fsx` 时 | `/fsx` | `run-case.sh`（加载 `${PREFIX}/scripts/env.sh 0 0`） |
| `WRF_DATA` | 数据不放默认位置时，`stage` 和跑算例都要设成同一个值 | `/fsx/wrf-data` | `stage-data.sh stage`、`run-case.sh` |
| `WORKDIR` | 不用默认作业目录时 | `/fsx/wrf-runs/<用户>/<算例>-<作业号>` | `matthew.sbatch`、`conus12km.sbatch` |
| `WRF_RUN_SCRIPTS` | 提交算例前必须设 | 无，例如 `/fsx/src/wrf-skills/wrf-run/scripts` | `matthew.sbatch`、`conus12km.sbatch` |
| `WRF_SKILL_SCRIPTS` | 只在计算节点上编译栈时（`wrf-fsx-stack-deploy`） | 无，例如 `/fsx/src/wrf-skills/wrf-fsx-stack-deploy/scripts` | `build-on-compute.sbatch` |
| `HPC_SRC_S3` | 只在中国区编译栈时 | 无 | `build-wrf-stack.sh` |
| `AWS_REGION` | 用 `--from`/`--upload` 读写 S3 时 | 无 | `stage-data.sh`（aws CLI） |

## 必须先问用户
- 要跑的队列和节点数：多节点作业按节点计费到缩容为止，先说明。
- 数据放在哪个 S3 前缀；往客户账号的 S3 上传数据前确认。

## Workflow

### 1. 准备数据
数据（NCAR 公开，SHA256 已锁定在 `scripts/stage-data.sh`）：

| 文件 | 大小 | 用途 |
|--|--|--|
| `matthew_1deg.tar.gz` | 167 MB | Hurricane Matthew，GFS 1 度，2016-10-06 至 10-08 |
| `geog_low_res_mandatory.tar.gz` | 150 MB | WPS 静态地形数据（低分辨率） |
| `v4.4_bench_conus12km.tar.gz` | 3.2 GB | CONUS 12 km 基准，可选 |

- 全球区域：头节点上直接 `WRF_DATA=/fsx/wrf-data scripts/stage-data.sh stage [--with-conus12km]`。
- 中国区：直连 NCAR 很慢。先在海外机器或本机 `scripts/stage-data.sh fetch [--with-conus12km] --upload s3://<bucket>/<prefix>`，再在头节点 `stage --from s3://<bucket>/<prefix>`；节点角色需要该前缀的读权限（生成集群配置时的 `--data-s3`）。
- skill 放在 FSx 上（例如 `/fsx/src/wrf-skills/wrf-run`，打包和解压见 `wrf-pcluster-deploy` 第 7 步），作业从那里的 `scripts/` 运行。
- `WRF_DATA` 必须属于运行 `stage` 的用户，且它和上级目录不能被其他用户改（带粘滞位的 1777 目录如 `/fsx` 可以）。
- **谁 stage 数据**：`run-case.sh` 只读当前用户或 root 控制的数据。每个数据目录（`matthew`、`WPS_GEOG_LOW_RES`、`v4.4_bench_conus12km`）必须有 `stage-data.sh` 写的 `.staged-from` 标记，它和往上到 `/` 的每一级属于 root 或当前用户（可写的目录必须带粘滞位），里面没有组或其他用户可写的文件、没有其他用户的文件，也不能有任何符号链接（出现就报错并给出第一个链接的路径；`stage-data.sh` 解压后发现链接同样直接报错），否则报错退出。`run-case.sh` 在 `source ${PREFIX}/scripts/env.sh` 之前还检查它是普通文件、属于 root 或当前用户、不能被组或其他用户写，所在目录往上的每一级同样规则。所以二选一：
  - 跑算例的用户自己 `stage`（各用各的 `WRF_DATA`，例如 `WRF_DATA=/fsx/wrf-runs/$(id -un)/wrf-data`，上级 `/fsx/wrf-runs` 是 1777）；
  - 管理员 `stage` 一份共享数据后 `sudo chown -R root:root /fsx/wrf-data`（之后要重新 stage 时先改回管理员所有）。
- `stage` 把每个包解压到新目录并记下校验值；`WRF_DATA` 下已有同名目录、但不是本脚本从校验过的包解出来的，会报错退出，删掉后重跑。
- `--upload` 只用于 `fetch`（写 S3），`--from` 只用于 `stage`（读 S3），混用会报错。

### 2. 功能验证：Matthew
默认作业目录在 `/fsx/wrf-runs/<用户>` 下，需要管理员先建好共享的上级目录 `sudo install -d -m 1777 /fsx/wrf-runs`；没有时提交前传 `WORKDIR`（当前用户自己的目录）。
```bash
export PREFIX=/fsx WRF_DATA=/fsx/wrf-data WRF_RUN_SCRIPTS=/fsx/src/wrf-skills/wrf-run/scripts
# export WORKDIR=<当前用户自己的目录>/matthew-1   # 没有 /fsx/wrf-runs 时
sbatch -p <queue> --ntasks-per-node=<每节点核数> $WRF_RUN_SCRIPTS/matthew.sbatch
```
- 依次运行 geogrid（2 进程）、ungrib（串行）、metgrid（2 进程）、real（4 进程）、wrf（作业的全部进程），48 小时，1152 步。
- 通过标准：WPS 三个程序都 `Successful completion`，9 个 met_em；real 和 wrf 都 `SUCCESS COMPLETE`；`result.txt` 有每步耗时。
  `result.txt` 里 `wrfout=1` 是正常的：namelist 的 `frames_per_outfile=1000`，48 小时的所有时次都写在同一个 wrfout 文件里。
- 作业状态：集群默认没有配置 Slurm accounting，`sacct` 不可用；运行中看 `squeue`，结束后看作业输出文件（`wrf-matthew-<作业号>.out`）和 `result.txt`。
- 精度对照：`compare.f90` 比较两次运行的 wrfout（`gfortran $(nf-config --fflags) compare.f90 -o compare $(nf-config --flibs)`，`./compare A B wrf`）。参考结果：风暴中心 9 个时次与 `-O2` 构建一致，中心气压差 ≤ 1.1 hPa（本仓库 `docs/benchmarks.md`）。

### 3. 性能和扩展性：CONUS 12 km
```bash
export PREFIX=/fsx WRF_DATA=/fsx/wrf-data WRF_RUN_SCRIPTS=/fsx/src/wrf-skills/wrf-run/scripts
for n in 1 2 4; do sbatch -p <EFA 队列> -N $n --ntasks-per-node=<每节点核数> $WRF_RUN_SCRIPTS/conus12km.sbatch; done
```
- 每个结果看 `result.txt` 里的 `mean_step_s`（去掉第一步）。
- 作业目录默认 `/fsx/wrf-runs/<用户>/<算例>-<作业号>`。管理员先建好共享的上级目录：`sudo install -d -m 1777 /fsx/wrf-runs`。`run-case.sh` 只在自己的目录里运行：进入后检查目录属于当前用户、没有经过符号链接、里面没有别人的文件，并且到根目录为止的每一级都不能被别人改（粘滞位目录除外），否则报错退出。
- 参考（`ieee`，3 次中位数）：c8g.16xlarge 1 节点 64 进程 0.488 s/步；c8g.24xlarge 1 节点 96 进程 0.387 s/步，2 节点 192 进程（EFA）0.201 s/步。
- 参考：c8g.16xlarge 单节点 64 进程，`ieee` 配置 0.498 s/步，`fast` 配置 0.481 s/步，WRF 默认 `-O2` 0.525 s/步。
- 多节点只在 EFA 队列上测；c8g.16xlarge 队列没有 EFA，多节点走 TCP，扩展性差，结果不代表 EFA 性能。
- 汇报扩展效率：`单节点耗时 / (N × N 节点耗时)`。

### 4. 汇报
- 每个算例：队列、节点数、进程数、每步耗时、墙钟时间、是否 `SUCCESS COMPLETE`、输出目录。
- 没跑的项目（例如 WRFDA、OBSGRID 的公开数据还没有）如实写 NOT_VERIFIED。

## 客户算例
- 用 `matthew.sbatch` 作模板：换成客户的 `namelist.wps`、`namelist.input` 和输入数据，WPS 静态数据用高分辨率版本（`geog_high_res_mandatory.tar.gz`，2.8 GB）。
- 进程数：纯 MPI（dmpar，`ieee` 配置）每个核一个进程，`OMP_NUM_THREADS=1`，`--bind-to core`；每个进程的格点不要太少（经验上不少于 15×15），否则通信占主导。
- `fast` 配置的栈要在作业里 `ulimit -s unlimited`；`run-case.sh` 检测到 `fast` 构建时会自动设置，设置不了会报错退出。
- I/O：大算例的 wrfout 写到 `/fsx` 下的作业目录；`io_form_history=2`（NetCDF）是默认，NetCDF-4 输入也能读。

## 参考
- `scripts/run-case.sh`：两个算例的运行逻辑，Slurm 内外都能用（Slurm 外用 `NP` 指定进程数）。
- `scripts/make_namelist.py`：从 WRF 自带的 em_real 模板生成 Matthew 的 namelist.input。
- `scripts/compare.f90`：比较两个 WRF/WPS NetCDF 文件（RMSE 和风暴路径）。
- 本仓库 `docs/benchmarks.md`：编译选项对比和多节点扩展的实测结果。
