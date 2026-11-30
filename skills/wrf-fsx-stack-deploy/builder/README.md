# 内置编译引擎

`hpc_build.sh` 及其模块、补丁和脚本：本 skill 用它把 WRF 栈编到 FSx 上（通常经由 `../scripts/build-wrf-stack.sh`）。
它最初取自 [aws-hpc-builder](https://github.com/aws-samples/aws-hpc-builder) 中 WRF 栈用到的部分（见 `SOURCE`，
许可证见 `LICENSE`），之后在本项目里直接维护。

## 包含的内容

| 部分 | 内容 |
|--|--|
| `hpc_build.sh` | 编译入口 |
| `modules/` | compiler（Arm Compiler for Linux 24.04）、openmpi、zlib、hdf5、pnetcdf、netcdf-c、netcdf-fortran、jasper、wrf、wps、wrfda、obsgrid；`sources.lock` 是所有源码包的 SHA256 |
| `modules/modules.dep` | 只保留上述模块的 `armgcc-openmpi` 依赖行 |
| `patch/` | aarch64 + Arm GNU + Open MPI 的 WRF、WPS 补丁，以及与编译器无关的补丁 |
| `scripts/` | 环境脚本模板、`wrf_common.sh`、`wrf_verify.sh`（验收）、`fetch_sources.sh`（准备源码缓存） |

只有一条编译路径：aarch64（AWS Graviton）+ Arm Compiler for Linux 的 GNU 编译器（`armgcc`）+ Open MPI。
`hpc_build.sh` 在其他架构上直接退出；`-c` 只接受 `armgcc`（不给时就是它），`-i` 只接受 `openmpi`，其他值报错退出。
其他编译器（armclang、Intel oneAPI、AMD AOCC/AOCL、NVIDIA HPC SDK、从源码编 GCC/LLVM/binutils/elfutils）、
其他 MPI、从源码编 CMake（改用系统包，需要 3.18 以上）和其他应用都已删除。

## 安全相关的默认行为
- 每个模块解压前按 `modules/sources.lock` 校验源码包；没有登记的包（例如改了版本）直接报错，
  确需使用时把该包的文件名写进 `HPC_UNPINNED_SOURCES`（只对列出的包放行）。
- 源码缓存（`HPC_SRC_CACHE`/`HPC_SRC_S3`）只取 `sources.lock` 里登记的包，复制到编译目录后再校验；
  缓存目录不能被其他用户写。
- Noah-MP 按 WRF 发布版本固定的 commit 检出。
- 下载都校验 TLS 证书（不用 `curl -k`）。没有"下载后不校验就编译或执行"的路径：Arm 编译器和每个源码包
  都在解压前按 `sources.lock` 校验，CMake 和其他工具来自系统软件源。
- `hpc_build.sh` 在执行任何命令前校验参数：`-p` 和 `HPC_SRC_CACHE` 必须是只含字母、数字和 `._/-` 的绝对路径且不含 `..`；
  `-M` 和 `HPC_WRF_VERSION` 只含字母、数字和 `._-`；`HPC_CPU_TARGET` 只能是 `native` 或 `neoverse-*`；
  `HPC_SRC_S3` 必须是合法的 `s3://<bucket>[/<prefix>]`。
- 已安装模块按 `${PREFIX}/aarch64/.world` 判断：指定版本时整行精确匹配，不指定版本时只匹配
  `<模块>-<不含 - 的版本>`（`wrf` 不会被 `wrfda-4.6.0` 匹配上）。
- 任何模块下载或编译失败，`hpc_build.sh` 都以非 0 退出，且不在 `.world` 里记录该模块；重跑时已完成的模块照常跳过。
- root 执行的安装不读取 `/tmp` 下的固定文件名；`env.sh` 的 `LD_LIBRARY_PATH` 不含空项（空项等于当前目录）。
- `${PREFIX}/log`、`${PREFIX}/spooler` 属于编译用户，权限 0755。
- 不做系统升级（`HPC_SYSTEM_UPDATE=1` 才做）。

## 修改

直接在这里改。改完先提交，再用 `../scripts/build-wrf-stack.sh` 在新的 PREFIX 下重新编译并验收（见 `../SKILL.md`）；
`build-wrf-stack.sh` 拒绝从有未提交改动的目录编译，编译日志第一行记录项目 commit 和 `builder-sha256`。

`builder-sha256` 是这个目录（不含 `hpc_build/` 和 `.git`）所有文件名和内容的 sha256。
`build-wrf-stack.sh` 总是要求用 `HPC_BUILDER_SHA256` 给出期望值（`package-skills.sh` 打包时打印），不一致就拒绝编译；
git clone 也一样，因为目录里的 `.git` 不能替自己作证。手工核对或给 git clone 取值时，用同一条命令在可信的副本（git clone 的对应 commit）上算一次，两边一致才说明编译用的是同一份代码：

```bash
cd builder && find . \( -path ./hpc_build -o -name .git \) -prune -o \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum
```
