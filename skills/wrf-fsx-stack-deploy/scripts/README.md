# WRF 4.6.0 arm64 共享软件栈

本目录在 AWS ParallelCluster Amazon Linux 2023 arm64 上构建 WRF、WPS、WRFDA 和 OBSGRID。默认安装位置（可用 `PREFIX` 覆盖，但必须在 `/fsx` 下）：

```text
/fsx/wrf-stack/${WRF_VERSION}     # WRF_VERSION=4.6.0
```

集群节点必须把同一个 FSx for Lustre 文件系统挂载到 `/fsx`。软件栈包含 Arm Compiler for Linux（参数 `ARM_COMPILER_VERSION`，默认 24.04）自带的 Arm GNU（`ARM_GNU_VERSION`，24.04 对应 13.2.0）、Open MPI 4.1.8、zlib、libpng、JasPer、HDF5、PnetCDF、NetCDF-C/Fortran 以及全部程序，不依赖 `$HOME`、`/opt/amazon/openmpi` 或其他节点本地工具链。

## 文件

- `control-build.sh`：全新部署的入口。依次校验源码、编依赖库，再并行编 WRF/WRFDA/OBSGRID，最后编 WPS；失败后可直接重跑。
- `build.sh`：可重复构建，支持 `sources|deps|wrf|wps|wrfda|obsgrid|all`。
- `fetch-sources.sh`：在下载快的地方（海外 EC2 或本机）按 `versions.lock` 下载、校验全部源码包，可选上传到 S3 缓存。
- `env.sh`：运行环境。新节点只需挂载 FSx 后 source 此文件。
- `verify.sh`：在 `env -i bash --noprofile --norc` 干净环境中重新执行验收；`--smoke <case_dir>` 可再跑一个小算例。
- `fsx-precheck.sh`：只读预检 FSx（状态、Lustre 版本、VPC/AZ、安全组端口、容量、是否已有栈）。
- `node-bootstrap.sh`：ParallelCluster `CustomActions.OnNodeConfigured` 脚本，只安装运行时辅助包，不更新整机。
- `versions.lock`：固定版本、提交和源码 SHA-256。
- `logs/`：逐组件配置和构建日志。
- `installed-versions.txt`：实际工具链版本。

## 先挂 FSx，再编译

`build.sh`、`control-build.sh`、`verify.sh`、`env.sh`、`node-bootstrap.sh` 开头都执行 `findmnt -t lustre /fsx`，未以 Lustre 挂载就报错退出，不会在本地盘创建 PREFIX。挂载示例（占位符换成自己的值）：

```bash
sudo mkdir -p /fsx
sudo mount -t lustre -o noatime,flock ${FSX_DNS}@tcp:/${FSX_MOUNTNAME} /fsx
findmnt -t lustre /fsx
```

## Arm 编译器（参数化，不回退系统 gcc）

`ARM_COMPILER_VERSION` 默认 24.04。官方 tar 安装到 ARM_COMPILER_PREFIX（默认 `/fsx/aarch64/opt`）：

```bash
tar xf arm-compiler-for-linux_${ARM_COMPILER_VERSION}_AmazonLinux-2023_aarch64.tar
cd arm-compiler-for-linux_${ARM_COMPILER_VERSION}_AmazonLinux-2023
sudo bash ./arm-compiler-for-linux_${ARM_COMPILER_VERSION}_AmazonLinux-2023.sh -a -i /fsx/aarch64/opt -f
```

换版本时同时设置 `ARM_GNU_VERSION`（该版本自带的 GNU 版本）和 `ARM_COMPILER_ARCHIVE_SHA256`（仅 24.04 内置校验值）。`build.sh` 要求 `gcc`/`gfortran` 解析到 `${PREFIX}/toolchains/gcc-${ARM_GNU_VERSION}/bin`，并把 `/opt/amazon/openmpi` 从 PATH 中剔除；发现系统路径即退出。

## 源码包和编译器包

`versions.lock` 的 `SOURCE_ARCHIVES` 列出每个源码包的文件名、SHA256 和上游地址（2026-11-26 逐个下载核对过），编译器地址是 `ARM_COMPILER_URL`。WRF 用 release 附件 `releases/download/v4.6.0/v4.6.0.tar.gz`；GitHub 按 tag 自动打包的 tarball 校验值不同。libpng 取自 WPS 自带的 `external/libpng-1.6.37`，不单独下载。

中国区直连上游只有 20–60 KB/s，先在海外 EC2 或本机准备 S3 缓存：

```bash
S3_SRC_URI=s3://${S3_BUCKET}/wrf-stack/src AWS_PROFILE=${AWS_PROFILE} AWS_REGION=${AWS_REGION} \
  ./fetch-sources.sh --with-compiler --upload
```

所有包最终都从 `SRC_CACHE`（默认 `/fsx/wrf-stack/src-cache`）读取。文件不在时，`build.sh` 按顺序尝试：

1. `ARM_ARCHIVE`：编译器包的本地路径（仅编译器包）。
2. `${SRC_CACHE}/<同名文件>`。
3. `S3_SRC_URI`：用 `aws s3 cp` 下载到 `SRC_CACHE`，需要实例角色有该前缀的读权限。
4. 编译器包用 `ARM_ARCHIVE_URL`（可以是预签名 URL），源码包用 `SRC_URL_BASE/<同名文件>`，由 curl 下载。
5. `UPSTREAM_FETCH=1`（默认）时最后直连上游地址。速度低于 `MIN_DOWNLOAD_BPS`（默认 51200 B/s）持续 60 秒就放弃，提示改用 S3 缓存。

下载的文件先按 `versions.lock` 校验 SHA256，不一致就删除临时文件并退出，不会进入缓存。日志只打印去掉查询参数的 URL，预签名参数不会进日志。若 `ARM_GNU_SOURCE_ROOT` 下还没有编译器，`build.sh` 会用定位到的包以当前用户运行官方安装器，`ARM_COMPILER_PREFIX` 必须可写。

## 构建

`WORKSPACE` 默认 `$HOME/wrf-stack-build-${WRF_VERSION}`，是本地临时目录，只放解压和中间产物。以 ec2-user 运行：

```bash
sudo mkdir -p /fsx/wrf-stack /fsx/aarch64 && sudo chown ec2-user /fsx/wrf-stack /fsx/aarch64
S3_SRC_URI=s3://${S3_BUCKET}/wrf-stack/src nohup setsid ./control-build.sh > /dev/null 2>&1 &
cat /fsx/wrf-stack/${WRF_VERSION}/build-stage
tail -f /fsx/wrf-stack/${WRF_VERSION}/logs/control-build.log
```

`control-build.sh` 的阶段（写在 `build-stage`）：`fetching-sources` → `building-toolchain-and-dependencies` → `launching-wrf-wrfda-obsgrid` → `wrf-complete-building-wps` → `component-builds-complete`。失败时停在 `source-fetch-failed`、`dependency-build-failed` 或 `component-build-failed`，各阶段日志是 `logs/<sources|deps|wrf|wrfda|obsgrid|wps>-driver.log`。修复后直接重跑，已验证的组件会跳过。同一 `PREFIX` 同时只允许一个总控进程。并发按 CPU 和内存（约 2 GiB/任务）自动分配，可用 `JOBS_TOTAL`、`WRF_JOBS`、`WRFDA_JOBS` 覆盖。

单组件重建：

```bash
./build.sh wrf
./build.sh wps
./build.sh wrfda
./build.sh obsgrid
```

只有版本 stamp 与产物验证同时通过时才跳过。强制重建指定目标：

```bash
FORCE=1 ./build.sh wps
```

构建脚本不会运行 `dnf update`、`yum update`，也不会用 sudo 安装构建包，也不需要访问 GitHub 上的 aws-hpc-builder 仓库。`versions.lock` 记录了沿用其依赖版本的 commit `e54b033e9584072395321d013d6ebe44792442a4`；`installed-versions.txt` 另记录 skill 所在仓库的实际 commit。包装脚本绕开了上游模块中的整机更新、sudo 安装、WPS 硬编码 WRF 4.5.2，以及 Open MPI 4.1.6 与新版 libfabric 的冲突。

## 新节点运行

ParallelCluster 节点先把 FSx 挂载到 `/fsx`，然后：

```bash
source ${PREFIX:-/fsx/wrf-stack/${WRF_VERSION:-4.6.0}}/env.sh
mpirun -np 2 "$WRF_DIR/main/wrf.exe"
```

Open MPI 按 c8g 的能力构建为 TCP/shared-memory 模式，不依赖 EFA/libfabric。`c8g.16xlarge` 不支持 EFA。

## ParallelCluster 节点初始化

将下面脚本配置为 `CustomActions.OnNodeConfigured`：

```text
s3://${S3_BUCKET}/wrf-stack/node-bootstrap.sh
```

脚本自己要负责挂载 FSx，所以不能放在 `/fsx` 上，要放在 S3（或其他不依赖 FSx 的位置）。脚本需要环境变量 `FSX_DNS` 和 `FSX_MOUNTNAME`（在 CustomActions 的 Args 或环境里传入）。它会：安装 `lustre-client`（若缺），向 `/etc/fstab` 写入 `${FSX_DNS}@tcp:/${FSX_MOUNTNAME} /fsx lustre _netdev,noatime,flock 0 0`（已有 `/fsx` 的 lustre 条目则不重复写），挂载后再校验 `env.sh`。若集群配置已由 ParallelCluster 的 SharedStorage 挂载 `/fsx`，这一段会直接跳过。

脚本安装的软件包：`libtirpc`、`tcsh`、`time`、`perl`、`which`、`findutils`。它不执行系统更新。

## 验收

```bash
/fsx/wrf-stack/${WRF_VERSION}/verify.sh
```

`verify.sh` 会自行进入干净环境，仅 source `env.sh`，检查命令路径（`mpirun`、`mpif90`、`wrf.exe` 等必须在 PREFIX 下）、MPI wrapper、两 rank MPI、NetCDF 写入后读回逐值比对（并解析 `ncdump`）、所有必需程序和 `ldd`。以 root 运行时会自动允许 `mpirun` 并打印 WARN，建议改用 `ec2-user`。缺少测试数据的算例输出 `NOT_VERIFIED`，在汇总里单独计数，不计入 `FAILURES`。

可选的小算例：`./verify.sh --smoke <case_dir>`。`case_dir` 要有 `namelist.input` 和 `met_em.d01.*`；脚本在临时目录里复制算例，依次执行 `mpirun -np 2 real.exe` 和 `mpirun -np 2 wrf.exe`，并检查 `rsl.out.0000` 含 `SUCCESS COMPLETE`。缺数据时记 `NOT_VERIFIED`。任何运行库引用 `$HOME`、`/opt/arm`、`/opt/amazon/openmpi` 或旧 `/fsx/aarch64` 都判定失败。

无 Slurm 时的本地启动方式：

```bash
source /fsx/wrf-stack/${WRF_VERSION}/env.sh
mpirun -np 2 ./real.exe
mpirun -np 2 ./wrf.exe
```

WPS 中 `ungrib.exe` 串行运行，`geogrid.exe` 和 `metgrid.exe` 使用两个 MPI rank。

## FSx 预检

```bash
FSX_ID=${FSX_ID} SUBNET_ID=${SUBNET_ID} AWS_REGION=${AWS_REGION} AWS_PROFILE=${AWS_PROFILE} \
  WRF_VERSION=4.6.0 ./fsx-precheck.sh
```

只调用 `describe-*` 和本机只读命令。检查项：Lifecycle、Lustre 版本 2.15、DeploymentType（`PERSISTENT_2` 通过；`PERSISTENT_1` 通过但 WARN，吞吐档位只有 50/100/200 MB/s/TiB，建议用 `PERSISTENT_2`；`SCRATCH_1`/`SCRATCH_2` 数据不持久，不适合存放共享软件栈，判 FAIL，设置 `ALLOW_SCRATCH=1` 才降为 WARN；其他值 FAIL）、与节点子网同 VPC/AZ、安全组放通 TCP 988 和 1018-1023、StorageCapacity。节点已挂载时再检查挂载的是不是这块 FSx、`lfs df -h`、剩余空间（`MIN_FREE_GB`，默认 100；整套软件栈约 7.5 GB，加上编译器包和编译中间文件约 30 GB，默认值留出余量）、FSx 是否为空，以及 `/fsx/wrf-stack/${WRF_VERSION}` 是否已存在（已存在只给 WARN，不要覆盖）。有 FAIL 就返回非 0。

## 迁移已有栈

已有栈如果不在 Lustre 上（例如曾经编在本地盘），不能直接使用：MPI wrapper、RPATH 和 `env.sh` 都按 `/fsx/wrf-stack/${WRF_VERSION}` 写死。先把真实 FSx 挂到 `/fsx`，再在 FSx 上重新执行 `build.sh all`。仅为拷贝而挂到其他路径时：

```bash
sudo rsync -aHAX --numeric-ids /local/wrf-stack/ /mnt/fsx-target/wrf-stack/
```

目标集群仍必须把该 FSx 挂载到 `/fsx`。
