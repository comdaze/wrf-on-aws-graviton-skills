# 编译引擎与 aws-hpc-builder

## 两者的分工
- [aws-hpc-builder](https://github.com/aws-samples/aws-hpc-builder) 是通用的 HPC 应用编译工具，
  覆盖多种 CPU、编译器、MPI 和应用（WRF、VASP、OpenFOAM 等），只管编译安装。
- 本项目只针对 WRF + Graviton4 + ParallelCluster + FSx for Lustre，覆盖编译、建集群、跑算例和验收。
  它带着 aws-hpc-builder 中 WRF 栈用到的部分（`skills/wrf-fsx-stack-deploy/builder/`），独立运行，
  不需要另外下载 aws-hpc-builder。

## 内置的版本
- 来源：aws-hpc-builder 上游 main（commit `e54b033`）加下面四个 PR 叠加后的 `pr/4-security-hardening`
  分支，具体 commit 见 `skills/wrf-fsx-stack-deploy/builder/SOURCE`。
- 只带 WRF 链的 12 个模块和对应补丁，文件与来源逐字节相同；`modules/modules.dep` 只保留这些模块的行。
- 更新：先改 aws-hpc-builder 并测试，再运行 `tools/sync-builder.sh <检出目录> <ref>`，重新编译验收后提交。
  不要直接改 `builder/` 里的文件，否则和上游 PR 会分叉。

## 提给上游的 PR（依次叠加）

| PR | 分支 | 内容 | 是否改变默认行为 |
|--|--|--|--|
| 1 | `pr/1-al2023-graviton-fixes` | AL2023 + Graviton + WRF 4.4+ 的修复：ACfL 以普通用户安装并修正 `/opt/arm` 路径、检查栈编译器；Open MPI 4.1.8 + EFA libfabric；NetCDF-C 启用 HDF5；WRF/WRFDA 用 release 包、按名称选 configure 选项、并行编译带补跑；WPS 跟随已编的 WRF 并加 4.6 补丁；fabtests 语法错误；解压时校验 WRF 包的顶层目录；Noah-MP 按 WRF 发布版本固定 commit | 默认版本改为 4.6.0；ACfL 需要普通用户运行；未登记 Noah-MP commit 的 WRF 版本需要在 `HPC_UNPINNED_SOURCES` 里列出 `noahmp-<版本>` |
| 2 | `pr/2-opt-in-features` | 可选功能：`HPC_SRC_CACHE`/`HPC_SRC_S3` 源码缓存、`sources.lock` 校验（WRF 链的模块解压前逐个校验，未登记即失败）、`fetch_sources.sh`、`HPC_CPU_TARGET`、`HPC_OPT_PROFILE`（默认 `fast`，保持原 `-Ofast` 选项）、OBSGRID 模块、`wrf_verify.sh` | WRF 链的模块改了版本而未登记 SHA256 时会报错 |
| 3 | `pr/3-shared-fsx-defaults` | 面向 FSx 共享栈的默认值：默认不做 `dnf update`（且不再把 dnf 的提示文本当命令执行）、`/fsx` 必须是 Lustre、`HPC_OPT_PROFILE` 默认 `ieee`、AL2 告警、README 和 CHANGELOG | 是，需要和维护者讨论 |
| 4 | `pr/4-security-hardening` | 上游原有代码的安全加固（AWS Security Agent 扫描结果）：下载不再用 `curl -k`；root 安装的 `env.sh`、提交模板和 `/etc/ld.so.conf.d` 配置不再经过 `/tmp` 固定文件名；`-m` 只接受已有模块名；`env.sh` 的 `LD_LIBRARY_PATH` 去掉空项（等于当前目录）；`mpi_settings.sh` 不再给所有用户关闭 Open MPI 的 root 保护（root 作业用 `HPC_MPI_ALLOW_ROOT=1`）；`wrf_verify.sh` 对未解析成绝对路径或非 root 可写的库判 FAIL | 下载要求有效证书；以 root 跑 MPI 作业要显式开启 |

- PR 1 到 PR 3 单独合并时只做过语法检查和改动范围核对，完整编译测试做的是全部叠加后的版本。
- 约一半改动在公共部分（`hpc_build.sh`、`compiler.sh`、`openmpi.sh`、`netcdf-c.sh`，PR 3 还改了 23 个模块的系统升级调用），
  会影响 VASP、OpenFOAM 等没有测试过的应用，提交时需要说明。

## 直接使用 hpc_build.sh

以有 sudo 权限的普通用户（例如 ec2-user）在 `builder/` 下运行，PREFIX 为 FSx 挂载点。通常用 skill 的
`scripts/build-wrf-stack.sh` 即可，它按下面的顺序调用并在节点本地目录编译：

```bash
export HPC_SRC_S3=s3://<bucket>/<prefix>      # 中国区：源码缓存，见 scripts/fetch_sources.sh
export HPC_CPU_TARGET=neoverse-v2             # Graviton4
./hpc_build.sh -p /fsx -m wrf -M 4.6.0
./hpc_build.sh -p /fsx -m wps -M 4.6.0
./hpc_build.sh -p /fsx -m wrfda -M 4.6.0
./hpc_build.sh -p /fsx -m obsgrid
/fsx/scripts/wrf_verify.sh                     # 在计算节点上验收
```
